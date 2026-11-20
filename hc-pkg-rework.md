# A stable layout for package databases

## Summary

TODO: to be written. The short of it is that we specify a directory layout for
package databases that tools can rely on. It's basically the layout GHC implements
today except that each unit is in its own directory instead of being a single file.

## What the Cabal specification says

[Section 3 of the Cabal specification](https://www.haskell.org/cabal/proposal/x272.html)
lays out the interface between Cabal and a Haskell compiler `hc`:

  - `hc` must provide an associated program `hc-pkg`, with the commands
    `register`, `unregister`, `expose`, `hide`, `list`, `describe` and `field`.

  - Unit descriptions are conveyed textually: `hc-pkg describe` returns a
    description "in precisely the syntax required by `hc-pkg register`".

  - How the compiler stores unit descriptions is its own business:
    "Registering a package with a compiler records the package information in
    some implementation-specific way; how it does so is not constrained by the
    Cabal."

The specification is mysteriously silent on the exact syntax used for unit
descriptions (§3.4 "Syntax of installed package description" is empty), which
means it says nothing about how the set of fields, or their meaning, may change
over time.

The specification has also fallen behind practice: `dump` and `recache`, two
`ghc-pkg` commands that build tools have long depended on, are not part of it.

## The asymmetry

The Cabal specification makes the on-disk storage of package databases a matter
private to each Haskell compiler. This results in a significant asymmetry: the
compiler can read its own package database as it likes, while all other tools
that wish to interact with the package database are forced to do so via a
separate `hc-pkg` process, and its associated textual format.

This section reviews how GHC stores package databases, and how they are read
and written today, at what cost. It then states what we require of a better
arrangement, and outlines how the asymmetry can be resolved.

### GHC's package database format

Before GHC 6.12, a package database was a single text file, `package.conf`,
which both `ghc-pkg` and `ghc` parsed. As parsing a single text file was slow
([GHC#2089](https://gitlab.haskell.org/ghc/ghc/-/work_items/2089)), GHC 6.12
changed it to become a directory of `.conf` files (one per unit) plus a
binary `package.cache` file that `ghc-pkg` regenerates each time the database
changes. This `package.cache` file was a `Binary` encoding of Cabal's
`InstalledPackageInfo` type.

To avoid depending on `Cabal` (e.g. to avoid locking users of the `ghc` library
into a single `Cabal` version), from GHC 7.10 the format changed: [GHC
got its own type](https://gitlab.haskell.org/ghc/ghc/-/commit/27d6c089549a2ee815940e6630a54cb372bbbcd2) ([`GenericUnitInfo`/`DbUnitInfo`](https://gitlab.haskell.org/ghc/ghc/-/blob/5b841d824afba607de31f9dafae3afca9ce528b9/libraries/ghc-boot/GHC/Unit/Database.hs#L103-113) in `ghc-boot`),
and the `package.cache` file has since had [two sections](https://gitlab.haskell.org/ghc/ghc/-/commit/8d7a1dcdbee47a980d0ecc8fa8e9336866a75d1b):
one for GHC, and then the full dump of all `Binary`-encoded
`InstalledPackageInfo` for `ghc-pkg`, with `ghc-pkg` being able to write both
and convert between them.

As a result, `package.cache` contains two sections, each private to the program
that reads them:

  - GHC's section is defined by a type in `ghc-boot`, and is only readable by
    GHCs that ship with the same (or compatible) `ghc-boot`. Its layout has
    changed between GHC releases with no change to the file's version number.
  - `ghc-pkg`'s section is serialised using the `Binary InstalledPackageInfo`
    instance of the `Cabal-syntax` it was linked against.

### Overview of package database interactions

Suppose we invoke `cabal-install` to build a library `q` which depends on
another library `p`. Today, that works as follows:

  1. Planning.

     `cabal-install`'s solver picks the exact version and flag assignment for
     each package that `q` transitively depends on.

     For each of these packages, the solver must know which units are already
     installed and what they depend on. For example, the only `ghc` library that
     can be used is the one bundled with the `ghc` executable, and using it
     means also using the exact `bytestring` and `containers` it was built
     against.

  2. Check what is already installed.

     The plan assigns a unit id to every unit that the build involves.
     `cabal-install` asks whether a unit with that id is already installed, in
     which case there is nothing left to do for it. Let us assume that this is
     the case for `p`, but not for `q`.

  3. Configure `q`.

     Cabal is given `p`'s name and exact unit id, and must figure out `p`'s
     version. Once it knows that, it does not need to consult the package
     database at all (see [`--promised-dependency`](https://cabal.readthedocs.io/en/latest/setup-commands.html#cmdoption-runhaskell-Setup.hs-configure-promised-dependency)).

     Other pieces of information are needed only for particular features. For
     example, `p`'s exposed modules list is needed for module re-exports, mixins
     and Backpack.

  4. Build `q`.

     Cabal only needs to know a few things about `p` at this stage, such as its
     include and library paths (e.g. to run preprocessors or `RPATH`
     calculation).

     Then Cabal invokes a Haskell compiler to build `q`'s Haskell modules,
     telling it exactly which package databases to use and which units are
     involved. In turn, the compiler needs to know which modules `p` provides,
     where to find its interface files, etc.

     If `q` imports a module that none of these units provide, the compiler
     also asks which other installed units expose that module, so that its
     error message can name the package missing from `q`'s dependencies.

  5. Register `q` into a specific package database.

     Cabal writes down `q`'s unit description, for the benefit of whichever
     tool goes through these steps for a package that depends on `q`.

Only the last step involves writing to a package database. Everything else
requires reading information from the package database:

| Units selected by | Question | Asked by |
|---|---|---|
| Unit id | Is this unit installed? What is its version? | `cabal-install`, Cabal |
| Unit ids and their dependencies | What do I need to build against these units? | Cabal, the compiler |
| Package name | Which units provide this package, and what do they depend on? | `cabal-install`'s solver |
| Module name | Which units expose this module? | the compiler |

### Reading package databases

GHC never goes through `hc-pkg`: it reads `package.cache` directly, in the form
that suits it, and reads nothing else. It does not look at the `.conf` files,
nor does it check whether `package.cache` is out of date with respect to them.

Other tools cannot do the same, as `package.cache` uses GHC's private format
which can change across GHC versions. Theoretically, Cabal could query `hc-pkg`
one unit at a time, but that means one process invocation per unit; moreover
`ghc-pkg` today is not very efficient at answering repeated queries of this
nature.  
In practice, Cabal asks for the unit descriptions of all units in the package
database at once using `ghc-pkg dump`, and then goes from there. `cabal-install`
does the same, reading all unit descriptions at once to build up its own
in-memory representation which it then indexes itself.

Both do so each time they run: `ghc-pkg` renders every unit description as
text, the tool parses that text back, and the result is discarded when the tool
exits. A tool could not keep it for its next run in any case, as it has no way
to know whether the package database changed in the meantime.

### Registering and installing units

To register a unit, `cabal-install` places a new `.conf` file into the package
database, and then calls `ghc-pkg recache`. The first step is exactly right: it
touches nothing but the new unit, and extends to several processes registering
concurrently. The second step is needed because GHC reads nothing but
`package.cache`. The problem lies in how it is carried out: `recache`
regenerates `package.cache` from scratch, re-parsing every `.conf` file in the
package database, although only one of them is new.

Registered units are of two kinds:

  - **In-place units** (e.g. local packages of a cabal project) keep their
    build artifacts within the build tree, while their unit descriptions (in
    separate package databases) point to these artifacts. As both the build
    artifacts and the unit descriptions are only written by a single tool (e.g.
    `cabal-install` invocations within that project), that tool is able to keep
    them consistent.
  - **Installed units** on the other hand place their build artifacts in
    a permanent location, typically one that is shared between projects and
    written to by several processes. In this case, no single tool is in a
    position to keep them consistent.

Today, the unit description of an installed unit is kept apart from its build
products: a `.conf` file in the package database points to build products
elsewhere. This is so even in the `cabal-install` store, which gives each unit
a directory for its build products, but keeps unit descriptions in a separate
package database.

### Benchmarks: package database reads & writes

We measured how much work (time/allocation) is spent reading off information
from a package database with an increasing amount of additional (irrelevant)
units, with the exact kind of queries GHC and Cabal perform, in the context of
real workloads:

| Additional units | none | 1,000 | 2,000 | 4,000 | 8,000 | 16,000 |
|---|---|---|---|---|---|---|
| `ghc -c` | 436 ms<br>395 MB | 477 ms<br>450 MB | 524 ms<br>507 MB | 696 ms<br>621 MB | 904 ms<br>853 MB | 1.59 s<br>1.3 GB |
| of which reading package databases | 0.2 ms (<1%)<br>2 MB (<1%) | 4.2 ms (1%)<br>24 MB (5%) | 12 ms (2%)<br>46 MB (9%) | 28 ms (4%)<br>91 MB (15%) | 58 ms (6%)<br>180 MB (21%) | 127 ms (8%)<br>357 MB (27%) |
| `Setup configure` | 366 ms<br>290 MB | 1.05 s<br>3.0 GB | 1.69 s<br>5.8 GB | 3.04 s<br>11.4 GB | 5.76 s<br>22.4 GB | 10.8 s<br>44.6 GB |
| of which reading package databases | 97 ms (27%)<br>181 MB (62%) | 750 ms (71%)<br>2.9 GB (97%) | 1.46 s (86%)<br>5.7 GB (98%) | 2.93 s (96%)<br>11.3 GB (99%) | 5.47 s (95%)<br>22.3 GB (>99%) | 10.6 s (99%)<br>44.6 GB (>99%) |

For this data, we used GHC 10.1 (commit 19ff36f2ae) and Cabal release 3.16.1.0,
on the codebase of `Cabal` itself:

  - For GHC, we ran `ghc -c` on `Distribution.Simple.Hpc`, and separately
    measured [`readPackageDbForGhc`](https://gitlab.haskell.org/ghc/ghc/-/blob/aefa0c1b9034e1d50950efbf4f40eb24394bd10d/libraries/ghc-boot/GHC/Unit/Database.hs#L397)
    by direct invocation.
  - For Cabal, we ran `Setup configure` on `Cabal`, and separately measured
    [`getInstalledPackages`](https://github.com/haskell/cabal/blob/8d1f5a33662be0db0654061fb53fb00e3f4417e0/Cabal/src/Distribution/Simple/GHC.hs#L470)
    by direct invocation (this leaves out `ghc-pkg`'s allocations).

(We also applied two custom patches to `ghc-pkg` to pick some low-hanging fruit,
improving its performance.)

The absolute figures don't matter much (they depend on the machine); what's
important here are the asymptotics and the relative cost of reading from package
databases. Package databases with thousands of units do arise in practice, e.g.
long-lived `cabal-install` stores.

`ghc -c` slows down as the package database grows, but reading the database
accounts for at most 10% of that runtime. The rest is GHC building its [`UnitState`](https://gitlab.haskell.org/ghc/ghc/-/blob/19ff36f2aede0ca2e554016ff22c71e73aa9803b/compiler/GHC/Unit/State.hs#L355)
from every unit up front (including hidden units). To avoid this, GHC would need
to build up its `UnitState` using only the transitive dependencies of the units
it cares about.

The central observation is how much more Cabal pays than GHC to read the same
information from the package database: at 16,000 units, GHC spends 127 ms and
357 MB reading the databases, while Cabal spends 10.6 s and 44.6 GB (!),
and pays this again each time it runs.

Writes are less frequent than reads, but they suffer from the same problem:
calling `ghc-pkg register` (as `Setup register` does) or writing a `.conf` file
and running `ghc-pkg recache` (as `cabal-install` does) decodes and re-encodes
every unit in the package database (`recache` even re-parses every `.conf`
file), which is a cost builds pay each time a unit is registered:

| Additional units | 1,000 | 2,000 | 4,000 | 8,000 | 16,000 |
|---|---|---|---|---|---|
| `./Setup register`: `ghc-pkg update` | 180 ms | 381 ms | 741 ms | 1.52 s | 2.76 s |
| `cabal-install`: write `.conf` file, `ghc-pkg recache`| 646 ms | 1.27 s | 2.45 s | 5.16 s | 10.8 s |

(NB: `ghc-pkg update` is faster because it loads the existing units from
`package.cache` and parses only the new description, while `recache` regenerates
`package.cache` by re-parsing every `.conf` file.)

### Requirements for package databases

#### Reads & writes

  - Queries require work that depends only on the result of the query and on
    how much the database changed since the tool last ran, not on the size of
    the database.

    Preferably, queries can be answered without requiring a separate program
    invocation.

  - Registering a unit is cheap compared to building it, even in large
    package databases.
    (Sub-linear registration, i.e. $o(n)$ in the size of the database, is not
    a hard requirement.)

  - Writes can be concurrent and are atomic.

#### Adoption

  - Tools read and write the package databases of every Haskell compiler in
    the same way; they don't need special logic for each different Haskell
    compiler.

  - Existing released tools must keep working. This includes GHC (and other
    Haskell compilers), Cabal and `cabal-install`.

  - Other build tools (Bazel, nix, Buck2) should preferably keep working
    unchanged. Where one of them does need changes to keep working, the
    required change should be small.

  - Non-Haskell users (Bazel, nix, Buck2) should be able to adopt the proposal
    without particular difficulties, if they choose to do so.

### Resolving the asymmetry

To resolve the asymmetry, we could extend the interface of `hc-pkg` to make it
able to answer, in reasonable time, the queries that its consumers want to ask.
But... which are those? The set of queries tools may want to make is not a
closed set that is known in advance, so an educated guess (informed by the
queries tools make today) would only be a best effort.

GHC never had that problem, as it is in control of its own format. Other tools
should be in the same position: able to derive their own view of the collection
of unit descriptions in a package database, which they should be able to keep
up to date cheaply.

This leaves the question of how tools get hold of the unit descriptions: handed
over by `hc-pkg` (as `ghc-pkg dump` does today), or read directly from where
they are stored.

What tools need from a package database follows from the kind of queries they
make:

  - To look up information by unit id, a tool only needs to read the unit
    description of that specific unit.
  - For queries that range over the whole package database (e.g. a lookup by
    package name), tools derive their own views of the data. To keep such
    views up to date, they need to be able to find out which units have been
    added since the tool last ran.
  - To register a unit, a tool needs to be able to add it without disturbing
    other units, or other tools doing the same concurrently.

Storing each unit as its own entry in the file system, named by its unit id,
provides all of this with no further machinery:

  - an entry is found by its unit id alone,
  - the file system records which entries exist and when each was last changed,
  - creating an entry is atomic,
  - separate entries do not interfere with each other.

Handing unit descriptions over through `hc-pkg` would instead require every
compiler to implement a mechanism that conveys what has changed. With one entry
per unit, all that is missing is for the specification to say what the entries
are, so that every tool can rely on them.

The same goes for GHC, whose own view of a package database is `package.cache`.
It can be kept up to date in the same way, by processing only the units that
have changed, instead of being regenerated from scratch as `ghc-pkg recache`
does today.

As for installed units, the unit description and the build products belong
together. If an installed unit is a single directory, which holds its unit
description alongside its build products, then:

  - A unit description and its build products appear together, when the
    directory is moved into place. Neither is ever present without the other.
  - Processes installing the same unit at the same time need no coordination:
    one of them wins.
  - Removing a unit is deleting its directory.
  - A unit is self-contained: it can be copied or moved as a whole.

A directory also leaves room for more to be recorded about a unit after it has
been installed, by adding to its directory, without replacing its unit
description: for example, that the unit has since been built with profiling
as well (see [§ Builds](#builds)).

This settles where unit descriptions are stored, but not their exact contents.
Once tools read unit descriptions directly, with no `hc-pkg` in between, two
more things need to be agreed upon.

The first is how a unit description is encoded. We keep the existing textual
format: it is what every tool already reads and writes, sometimes by hand. Its
main drawback is the cost of parsing, which matters much less once a tool
parses a unit description once and keeps the result, instead of parsing all of
them each time it runs.

The second is what the fields of a unit description are, what they mean, and
how they may change over time.

## History of changes to unit descriptions

The Cabal specification does not say what the fields of a unit description are,
what they mean, or how they may change over time (§3.4). To fill this in, we
first look at how unit descriptions have changed in practice.

Over time, tools change what they record about installed units, and they may
also change their internal representation of that information. These changes may
or may not need to reach the stored format; when they do, it affects readers
that do not know about the change (e.g. readers who only understand the old
version of the format).

The first question is whether anything actually changed; two isomorphic ways of
representing information should be stored the same way, according to the
[principle of equivalence](https://ncatlab.org/nlab/show/principle+of+equivalence).  
If something did change, can we meaningfully compare the old and the new, i.e.
can we take one side and [**forget**](https://ncatlab.org/nlab/show/forgetful+functor)
some things to obtain the other? If we can't, the meaning changed, and no
design of the serialisation format can make up for that. If we can, the change
is a combination of [stuff, structure, properties](https://ncatlab.org/nlab/show/stuff,+structure,+property):

  - **Stuff** concerns which objects are being described. Here, we are talking
    only about installed units, but allowing executables to be registered
    (an addition suggested in [Cabal#8434](https://github.com/haskell/cabal/issues/8434))
    would constitute new stuff.

  - **Structure** is the information we record about the objects we are
    describing. For example, the units a unit depends on (`depends`), or the C
    libraries it must be linked against (`extra-libraries`).

  - **Properties** are facts that are guaranteed to hold; the data
    representation doesn't change. For example:  
      - a free text field may have the property of being a valid Haskell module
        name.
      - a package database may (or may not) guarantee that it has at most one
        entry per (package name, version) pair.

| | Cabal | GHC |
|---|---|---|
| Isomorphic | free-text fields [from `String` to `ShortText`](https://github.com/haskell/cabal/commit/bd2d0b2391d5156f93b36b677819e929a0b04ffd) (2019); [`UnitId` made abstract](https://github.com/haskell/cabal/commit/579fd676a6f066775dcce9427c8463d0dbae101f) (2016) | fields [from `String` to `ShortText`](https://gitlab.haskell.org/ghc/ghc/-/commit/7fdcce6d4d13a10a1b2336c1d40482c64dba664d) (2020) and [renamed](https://gitlab.haskell.org/ghc/ghc/-/commit/10a2ba90aa6a788677104cc43318c66f46e2e2b0) (2020) |
| Stuff added | Backpack's indefinite and instantiated units: [`indefinite` and `instantiated-with`](https://github.com/haskell/cabal/commit/3de0e4c43d17a78a9ef261f11619e8cdbb549f85) (2016) | the same units, with [recursive unit ids](https://gitlab.haskell.org/ghc/ghc/-/commit/00b530d5402aaa37e4085ecdcae0ae54454736c1) (8.2) |
| Stuff removed | none | none |
| Structure added | [`extra-ghci-libraries`](https://github.com/haskell/cabal/commit/b0593259ad4df9eacbe92f8cff6c2158776cf068) (2006), [`synopsis`](https://github.com/haskell/cabal/commit/0cfef5e21242e89a08747e721b0f584f0e0da450) (2011), [`trusted`](https://github.com/haskell/cabal/commit/31fce20bf6a0191e26e640d1c464deea00c8ac4d) (2011), [`data-dir`](https://github.com/haskell/cabal/commit/7fa8f88413c10af130029d959595c54b959da52c) (2014), [`abi`](https://github.com/haskell/cabal/commit/b083151f2a01ad7245f21502fd20f21189ab7665) (2015), [`dynamic-library-dirs`](https://github.com/haskell/cabal/commit/d2da65587b153df69bb9cdb6aeccc46f2b52fba8) (2016), [`abi-depends`](https://github.com/haskell/cabal/commit/b45332b254b523c568861cf1f48185d8b305a385) (2016; its values are pairs), [`package-name` and `lib-name`](https://github.com/haskell/cabal/commit/14b7cf16fe75de60dbbd16e0cded79c58b554dfd) (2017), [`cxx-options`](https://github.com/haskell/cabal/commit/23d8dcd3a709ef163bf917443ac47092a1ec79a6) (2018), [`visibility`](https://github.com/haskell/cabal/commit/9f2867c2123efb4255c6ebf67ac5ea6f346719a9) (2018), [`library-dirs-static` and `extra-libraries-static`](https://github.com/haskell/cabal/commit/bf32602db5770a312fe632b997ff9b7c7e4d0329) (2019), [`bytecode-library-dirs`](https://github.com/haskell/cabal/commit/11e3a109c9f9fb3ff99576e7a87dc1c6b8fb66be) (2025). | [`abi-depends`](https://gitlab.haskell.org/ghc/ghc/-/commit/ee4e1654c31b9c6f6ad9b19ece25f040bbbcbd72) and [`dynamic-library-dirs`](https://gitlab.haskell.org/ghc/ghc/-/commit/f41a8a369796985a75dd618b969292e1e7033112) (8.2); [bytecode library directories](https://gitlab.haskell.org/ghc/ghc/-/commit/8f9ae3397dbcbb4b0bd7a574ffc6b1fbaa137b6c) and [static library fields](https://gitlab.haskell.org/ghc/ghc/-/commit/1ac1a54108cc20a55acfb3ff722bc10593ab965b) (10.0) |
| Structure removed | `hugs-options`, no longer in the type but [still accepted by the parser](https://github.com/haskell/cabal/blob/8d1f5a33662be0db0654061fb53fb00e3f4417e0/Cabal-syntax/src/Distribution/Types/InstalledPackageInfo/FieldGrammar.hs#L81) | none |
| Property added | module names [typed as `ModuleName`](https://github.com/haskell/cabal/commit/fa5be93f1457e8b4addd9eba8be77bdaccf396fc) (2015) | none |
| Property removed | Every item of `depends` is a package name and version: [`id` added, and `depends` changed from package ids to installed package ids](https://github.com/haskell/cabal/commit/b1d6a488a8ed68d84c6967f6e4ff733f66827e34) (2009).<br>Every item of `exposed-modules` is a plain module name: entries [gained re-export targets](https://github.com/haskell/cabal/commit/1f8a0a20c7a010b50fbafc0effde9bcd663d8716) (2014). | At most one entry per package name and version: [`ghc-pkg --enable-multi-instance`](https://gitlab.haskell.org/ghc/ghc/-/commit/dd3a7245d4d557b9e19bfa53b0fb2733c6fd4f88) (7.10) |
| Meaning changed | How a package is identified: package keys, component ids and unit ids, [2014](https://github.com/haskell/cabal/commit/41610a0b5ae80067a836d8dd0f6640f320aaf1d9), [2015](https://github.com/haskell/cabal/commit/b083151f2a01ad7245f21502fd20f21189ab7665), [2016](https://github.com/haskell/cabal/commit/ef41f44e060ba4a8333d99c7b4c8fa741c4b8fab).<br>`license` [became an SPDX expression](https://github.com/haskell/cabal/commit/ffbfafd6a0b5ee2558914bb792a9b6e5baf0aaba) or a legacy license name (2017) | Package keys [replaced by unit ids](https://gitlab.haskell.org/ghc/ghc/-/commit/b92a51f5e235fc22a9ae0d76735b50f095665fb7) (8.0) |

Almost all changes were non-breaking in principle:

  - Isomorphisms and new properties needn't alter the format.  
    (Not true today, as `ghc-pkg` derives the format from a Haskell type.)
  - Added and removed fields leave older readers seeing what they saw before.  
    The textual format handles these with ease.
  - Backpack's addition of indefinite and instantiated units left ordinary units
    unchanged.

As for the breaking changes:

  - In 2009, `depends` kept its name while its contents changed.  
    In 2014, re-exported modules were moved into `exposed-modules`.  
    In both cases, the new information should have gone in a new field, which
    would have avoided breakage.

  - From 2014, package databases began allowing several entries per
    (package name, version) pair.  
    Between 2014 and 2016, the move to unit ids fundamentally changed how
    packages are identified. [GHC 8.0's release notes](https://gitlab.haskell.org/ghc/ghc/-/blob/4986837f8168cacf95c24fecc84d7b36c47f3c11/docs/users_guide/8.0.1-notes.rst#L12-19)
    documented that this required a new Cabal version to be used.  

  - In 2017, `license` started to be used for SPDX license expressions alongside
    legacy license names. The two overlap; for example Cabal reads the legacy
    `MIT` license as if it were the SPDX `MIT` license. In theory this should
    have become a new field as well, although this is more of a technicality.

The textual format never properly accounted for these breakages: at best, an
older reader got a warning (and not even that for the `depends` (2009) change), but
then carried on and misread. Of course, no format can make an older reader
understand a genuinely new concept, but we can at least stop a reader before it
blunders on.

### Requirements for unit descriptions

  - A reader can tell when a unit description relies on something it does not
    understand, so that it knows not to proceed.

  - Adding a new field (however its values are represented) needs a release only
    of the tool that wants this field. No coordination required between e.g. GHC
    and Cabal.

  - Internal details about how any particular tool represents unit descriptions
    must not require changes to the format.

## Proposal

TODO: flesh this out.

### Package database layout

`<pkgDbRoot>/<unit-id>/unit.conf`

The unit description keeps the `.conf` extension, as its contents are in the
same format as today's `<unit-id>.conf` files.

Paths in a unit description may start with `${unitroot}`, which stands for the
directory that contains the unit description (as `${pcfiledir}` does in
`pkg-config`). This is what allows a unit to be copied or moved as a whole.
`${pkgroot}` keeps its current meaning: the directory that contains the package
database.

### Writes and change detection

  - writers: write-to-temp and rename, remove by unlink; then call
    `hc-pkg recache`. An existing unit description is never edited in place,
    but it can be replaced by a new one in the same way (e.g. when an in-place
    unit is rebuilt, or by `hc-pkg expose`/`hide`)
  - `hc-pkg recache` brings the compiler's own cache up to date by processing
    only what has changed, and marks the package database as changed, so that
    one stat answers "anything changed?"
  - readers: a listing gives the units that were added or removed; the
    modification time of a unit description tells whether it was replaced
  - registering a unit is complete once `hc-pkg recache` has run. If a writer
    is interrupted before calling it, the unit is present but the compiler
    does not know about it yet; the next `hc-pkg recache`, by any tool, repairs
    this. `recache` is cheap and can be repeated safely.
  - existing writers: a `<unit-id>.conf` file placed directly in a package
    database, as existing tools do, is a request to register that unit.
    `hc-pkg recache` moves it to `<unit-id>/unit.conf` (replacing any unit
    description already there) and prints a deprecation warning. If it cannot
    do so, it fails with an error; it never ignores such a file. After
    `recache`, a package database only contains unit directories, and tools
    that read it directly can disregard any `<unit-id>.conf` file they come
    across, as that unit is not registered yet. This is a transitional
    mechanism, to be removed in a later release.
    TODO: test with released `cabal-install`, nix and Bazel.

### Unit descriptions

  - unit descriptions keep the existing textual format; its syntax is
    specified once, as a general syntax for records, so that it can serve for
    other kinds of records later on
  - registry, must-understand fields, etc

## Impact

- GHC: no change to the compiler. It keeps reading `package.cache` and nothing
  else.

  Hadrian would need to install GHC's own libraries using the new layout.

- `ghc-pkg`: reads and writes package databases in the new layout, writing
  atomically; keeps its textual interface for existing tools. `recache` and
  `register` bring `package.cache` up to date by processing only the units that
  have changed, instead of regenerating it from scratch. They also mark the
  package database as changed, for the benefit of tools that read it directly.
  It translates `${unitroot}` when writing `package.cache`, so that GHC does not
  need to know about it, and expands it in its textual output as it does
  `${pkgroot}`. For a transitional period, `recache` converts any
  `<unit-id>.conf` file it finds in a package database to the new layout, with
  a deprecation warning.

- Cabal: reads unit descriptions directly, instead of calling `ghc-pkg dump`.
  It keeps no view of its own.
  - When it is given its dependencies by unit id (as `cabal-install`, Stack
    and nix do), it reads only the unit descriptions of those units and of
    their transitive dependencies, each found by its unit id.
  - Otherwise, it reads every unit description, as it must find units by
    package name.

  To register a unit, Cabal either calls `hc-pkg register`, which is unchanged,
  or writes the unit description itself and calls `hc-pkg recache`. In the
  latter case it writes the unit description in the new layout. Released
  versions, which write a `<unit-id>.conf` file, keep working for as long as
  `recache` converts such files.

  Cabal keeps using `hc-pkg` as it does today for compilers that do not
  implement the proposal.

- `cabal-install`: keeps its own view of each package database, in a format of
  its choosing, and brings it up to date on each run; installs a unit into its
  store as a single directory that includes the unit description, and then
  calls `ghc-pkg recache` as it does today. The store no longer has a separate
  package database: the store directory itself is the package database.

- Other compilers: nothing required; tools keep using their `hc-pkg`. Adopting
  the layout gives tools direct access to their package databases as well.

- Other tools: they may adopt the layout if they choose to.
  - Buck2 registers units with `ghc-pkg register`: nothing required.
  - nix writes `.conf` files and calls `ghc-pkg recache`: expected to keep
    working for as long as `recache` converts such files, and to move to the
    new layout eventually. TODO: verify.
  - Bazel does the same, but as build actions with declared inputs and
    outputs, in which `recache` cannot move files. It is expected to need a
    small change: write the new layout, or use `ghc-pkg register`.
    TODO: verify.

## Benchmark results

We measured the ideas outlined in this proposal on the same package databases,
with the same GHC, Cabal and units being queried as in
[§ Benchmarks: package database reads & writes](#benchmarks-package-database-reads--writes).
Package databases were converted to the proposed layout, with every unit
description moved unchanged to `<unit-id>/unit.conf`. The prototype contained
the following work:

  - **`hc-pkg recache`**, implemented as the proposal describes. It stats
    every `unit.conf`, comparing their modification times with those it
    recorded in its own section of `package.cache`, and parses (with `Cabal`'s
    parser) only the unit descriptions that are new or changed.  
    It then writes GHC's section of `package.cache` in GHC's existing format.  
    GHC itself is unmodified.
  - **Cabal configure**: Cabal's existing parser reads the unit descriptions of
    the dependency closure, directly from the file system by unit id lookup.
  - **`cabal-install`'s view** we implemented as a single file per package
    database, containing:
      - for each unit, only the fields that are needed for the queries,
      - an index of the units by unit id (recording modification times),
      - an index of the units by package name,
      - the stamp of `package.cache` when the view was made, so that a single
        `stat` can be used to check staleness.
    For building or updating the view, we used `Cabal`'s parser but also a much
    faster plain-syntax parser that skips fields it doesn't need (by looking at
    line starts) and keeps the fields it wants as slices of the input.

### Reads

The main issue with the status quo is that lookups require loading the whole
database, and this work is repeated due to lack of incrementality.

The proposal addresses this by allowing tools to directly browse the package
database (giving `Cabal` the ability to look up by unit id directly), and by
providing proper incrementality so that tools can update their own views of the
database while only paying for the full parse once.

| Additional units                                      |  1,000 |  2,000 |  4,000 |  8,000 | 16,000 |
|-------------------------------------------------------|--------|--------|--------|--------|--------|
| **Today**                                             |        |        |        |        |        |
| Cabal configure pkg-db reads                          | 750 ms | 1.46 s | 2.93 s | 5.47 s | 10.6 s |
| GHC start-up pkg-db reads                             | 4.2 ms |  12 ms |  28 ms |  58 ms | 127 ms |
| **Proposal**: `cabal-install`                         |        |        |        |        |        |
| View from scratch (Cabal's parser)                    | 746 ms | 1.22 s | 2.60 s | 5.15 s | 10.6 s |
| View from scratch (plain-syntax reader)               | 6.9 ms | 16 ms  | 32 ms  | 76 ms  | 142 ms |
| Refresh view, nothing changed     	                  | 15 µs  |  12 µs |  10 µs |  14 µs |  11 µs |
| Refresh view, one new unit   	                        | 2.5 ms | 5.6 ms |12.9 ms |25.6 ms |  55 ms |

We see that `cabal-install` can create its view from scratch from textual unit
descriptions in about the same time as it takes GHC today to read its binary
cache, as long as we use an appropriate parser.  
The more important part is that we no longer need to pay this cost for every
startup, as `cabal-install` would have its own cache that it could cheaply keep
up to date.

| Additional units                                      |  1,000 |  2,000 |  4,000 |  8,000 | 16,000 |
|-------------------------------------------------------|--------|--------|--------|--------|--------|
| **Today**                                             |        |        |        |        |        |
| Cabal configure pkg-db reads                          | 750 ms | 1.46 s | 2.93 s | 5.47 s | 10.6 s |
| **Proposal**                                          |        |        |        |        |        |
| Cabal configure query                                 |  15 ms |  16 ms |  13 ms |  14 ms |  14 ms |
| `cabal-install`: are the plan's units installed?      |  16 µs |  13 µs |  15 µs |  16 µs |  17 µs |
| `cabal-install`: solver query	                        |  76 µs |  90 µs |  73 µs |  76 µs |  79 µs |

The last two rows include the time to open the views (one for each package
database involved) by memory mapping them; queries read off just what they need.

The upshot is that, with the proposal, queries no longer depend on the size of
the package database.

### Writes

Today, writes are slow because `ghc-pkg` needs to regenerate `package.cache`;
with `recache` it is regenerated from scratch by re-parsing every `.conf` file.
This is unnecessary: `ghc-pkg` could instead keep, in its own section of
`package.cache`, the modification time of each unit description it has processed,
and re-parse only those that are new or changed. This needs no change to the
layout or to the specification, so `ghc-pkg` could do it today. The numbers
below reflect that.

| Additional units                                       |  1,000 |  2,000 |  4,000 |  8,000 | 16,000 |
|--------------------------------------------------------|--------|--------|--------|--------|--------|
| **Today**                                              |        |        |        |        |        |
| `ghc-pkg register`                                     | 180 ms | 381 ms | 741 ms | 1.52 s | 2.76 s |
| write `.conf` file and call `ghc-pkg recache`          | 646 ms | 1.27 s | 2.45 s | 5.16 s | 10.8 s |
| **With incrementality**                                |        |        |        |        |        |
| `hc-pkg recache`, nothing changed                  	   | 5.4 ms | 9.2 ms | 15 ms  | 29 ms  | 49 ms  |
| Write `<unit-id>/unit.conf` and call `hc-pkg recache`  | 10 ms  | 15 ms  | 26 ms  | 49 ms  | 95 ms  |
| Unregister one unit                                    | 7.7 ms | 14 ms  | 23 ms  | 51 ms  | 86 ms  |

What's important is that the proposal's write protocol (write the unit
description, rename it into place, call `hc-pkg recache`) is the one in use
today, so it does not stand in the way of this improvement.

Note that `hc-pkg recache` could be further improved to avoid needing to
perform a full filesystem scan.

## Alternatives

- extend `hc-pkg` with selective queries, optionally with a binary wire format
- a shared binary on-disk format (e.g. Apache Arrow, SQLite)
- a binary encoding (e.g. CBOR) for individual unit descriptions

## Extensions

### Builds

`cabal-install` derives unit ids via nix-style input hashing: a unit id is a
hash of everything that goes into building the unit, including the unit ids of
its dependencies.

A unit can be built in several *ways* (vanilla, profiling, dynamic,
etc.) and with various options (e.g. optimisation levels). The issue is that
`cabal-install` hashes **all** inputs together when computing unit ids. An
undesired consequence is that enabling profiling also requires rebuilding the
vanilla way, as the unit id of every unit involved changes.

To avoid this, we could allow several *builds* to be registered for a given
unit id, each with its own ways, ABI and build products. Compilers and build
tools would then select which build of each unit to use, for example:

  - profiled dependencies, to link a profiled program;
  - vanilla/dynamic/bytecode dependencies (as appropriate), to run a Template
    Haskell splice.

The layout proposed here deliberately takes this into account: as each unit has
a directory of its own, it allows a build to be recorded by adding to that
directory, with its own description and build products, leaving untouched the
unit description and any builds already there.

