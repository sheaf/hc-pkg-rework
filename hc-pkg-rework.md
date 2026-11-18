# A stable binary interface to package databases

## Summary

The Cabal specification defines the *installed package description* as the way
for the build system to tell the compiler which libraries are available.
What it describes is nowadays called a *unit* (as it is not a package in Cabal's
sense), so in this document we will call these **unit descriptions**.

The specification gives the build system a single mechanism for working with
unit descriptions: the compiler's `hc-pkg` program, which registers units one at
a time and answers queries in a textual format. This falls short in a few respects:

  - There is no way to ask for only the units and fields that are needed.
  - Every query goes through text.
  - There are no rules for how unit descriptions may change over time.

We propose an extension to `hc-pkg` with selective queries and a new binary IPC
format, and define a shared registry that specifies a stable meaning for each
field of a unit description.

All tools that work with `hc-pkg` today keep working; the on-disk representation
of package databases remains a matter private to each Haskell compiler.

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

As far as we are concerned, we find the specification to be incomplete in two
significant ways:

  1. It is mysteriously silent on the exact syntax used for unit descriptions
     (§3.4 "Syntax of installed package description" is empty), which means it
     says nothing about how the set of fields, or their meaning, may change over
     time.

  2. It provides no way to query several unit descriptions at once, nor to ask
     for multiple fields without asking for all of them. All it defines are:

       - `describe`: all fields of one unit,
       - `field`: one field of one unit,
       - `list`: the names of all units (without any fields).

     In practice, this gap was filled by `ghc-pkg dump` (which Cabal has relied
     on since 2008), but it's a crude solution.

## Planning and executing a build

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

## Status quo

Today, nearly all of these queries are answered by reading every unit.

In the example above, Cabal needs to know only a few things about `p` (and its
transitive dependencies). Theoretically, Cabal could query `hc-pkg` one unit at
a time, but that means one process invocation per unit; moreover `ghc-pkg`
today is not very efficient at answering repeated queries of this nature. In
practice, Cabal asks for the unit descriptions of all units in the package
database at once using `ghc-pkg dump`, and then goes from there.

`cabal-install` does the same, reading all unit descriptions at once to build up
its own in-memory representation which it then indexes itself. To check what is
already installed, it does not consult the package database at all: it lists the
contents of the directory it installs units into.

Registering `q` goes through `hc-pkg` as well: Cabal renders `q`'s unit
description to text and hands it over (either piping it to `hc-pkg register`,
or writing a `q-abc.conf` file directly and then calling `ghc-pkg recache`).

The compiler is in a different position: it never goes through `hc-pkg`, and
is free to read its own package database in whichever way it likes. GHC also
reads every unit at start-up, whichever units it was asked to use, and works
out from them which unit exposes which module.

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

The net result is that `package.cache` contains two sections, each private to the
program that reads them:

  - GHC's section is defined by a type in `ghc-boot`, and is only readable by
    GHCs that ship with the same (or compatible) `ghc-boot`. Its layout has
    changed between GHC releases with no change to the file's version number.
  - `ghc-pkg`'s section is serialised using the `Binary InstalledPackageInfo`
    instance of the `Cabal-syntax` it was linked against.

This does abide by the Cabal specification: how GHC stores unit descriptions
is its own private business; all it is required to do is expose functionality
for interacting with it via `ghc-pkg`. This does however mean that, while both
`ghc` and `ghc-pkg` have in effect moved to a `Binary` encoding, `Cabal` is
still forced to interact with package databases via text. The information Cabal
wants is already stored in binary form (twice!), but neither copy has a format
that anyone other than its writer can rely on.

## Benchmarks: package database reads & writes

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
and nearly all of it is for irrelevant units (that the package does not depend
on).

Writes are less frequent than reads, but they suffer from the same problem:
calling `ghc-pkg register` (as `Setup register` does) or writing a `.conf` file
and running `ghc-pkg recache` (as `cabal-install` does) decodes and re-encodes
every unit in the package database (`recache` even re-parses every `.conf`
file), which is a cost builds pay each time a unit is registered:

| Additional units | 1,000 | 2,000 | 4,000 | 8,000 | 16,000 |
|---|---|---|---|---|---|
| `./Setup register`: `ghc-pkg update` | 180 ms | 381 ms | 741 ms | 1.52 s | 2.76 s |
| `cabal-install`: write `.conf` file, `ghc-pkg recache`| 646 ms | 1.27 s | 2.45 s | 5.16 s | 10.8 s |

To address these issues, we suggest that Cabal be able to query `hc-pkg` for
only the units and fields it cares about, doing so with a binary format. This
requires Cabal and `hc-pkg` to agree on the meaning and runtime representation
of fields in unit descriptions. For this agreement to last, it must account for
how unit descriptions change in practice.

## History of changes to unit descriptions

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

## Requirements

From the above analysis we derive the following requirements.

### Reads

  - All the queries that build tools ask in the table of
    [§ Planning and executing a build](#planning-and-executing-a-build)
    can be answered with a cost proportional only to the units and fields
    concerned, not to the overall size of the package database. (This leaves
    out the query by module name: only the compiler asks this, and it can
    continue to answer it by its own means.)

  - A build tool needs only a bounded number of `hc-pkg` invocations, however
    many units it is concerned with.

  - The database should support a mechanism to let build tools know that it has
    changed since they last read it.

  - Build tools can query the package databases of all Haskell compilers that
    support this proposal in the same way.

### Writes

  - Registering a unit is cheap compared to building it, even in large
    package databases.
    (Sub-linear registration, i.e. $o(n)$ in the size of the database, is not
    a hard requirement.)

  - Several processes can register units into the same package database at
    the same time, without coordinating with each other.

  - Reproducibility: the answer to a query (including stamps) depends only on
    the query and on the records in the package databases, whichever tool wrote
    them, even when that tool does not know all of their fields. Moreover, where
    a package database is stored on disk should not affect its contents.

### Compatibility across unit description changes

  - A reader can tell when a unit description contains a field it does not
    understand.

  - Adding a new field (however its values are represented) needs a release only
    of the tool that wants this field. No coordination required between e.g. GHC
    and Cabal.

  - Internal details about how any particular tool represents unit descriptions
    must not require changes to the format.

### Adoption

  - Existing released tools must keep working. This includes GHC (and other
    Haskell compilers), Cabal, `cabal-install`, other build tools (Bazel, nix,
    Buck2).

  - Non-Haskell users (Bazel, nix, Buck2) should be able to adapt to the new
    format without particular difficulties, if they choose to do so.

  - The library that encodes and decodes the binary format, used by both
    `ghc-pkg` and Cabal, must have only `boot` package dependencies and build
    with every GHC version that Cabal supports.

## Proposal

The proposal consists of three components:

  - an extension of the Cabal specification, filling in what the original
    left out:
      - what the fields of a unit description are, and how they may change;
      - the contents of a package database, and stacks of package databases;
  - extensions to the `hc-pkg` interface to support selective queries;
  - a standardised binary format for the input and output of `hc-pkg`.

### Extension to the Cabal specification

#### Unit descriptions

Each unit description is specified by field/value pairs, in which fields are
identified by name. Fields are sorted textually (the specific ordering is
defined in [§ A binary IPC format](#a-binary-ipc-format)).  
All fields except the unit id (the field named `id`) are optional, in the sense
that writers may leave any of them out, and the registry never makes any other
field a required field.

A shared registry fixes, once and for all, the following information about each
field:

  - its meaning, which must stand alone (for instance, a field may refer to
    other units by unit id, but not index into other fields);
  - its type (which determines its encoding: see [§ Records](#records));
  - what it means to leave it out (e.g. "no dependencies" for `depends`);
  - whether it is **must-understand**, i.e. whether a reader that ignores it
    risks misinterpreting the rest of the unit description.

The initial contents of the registry are given in
[§ Appendix: the initial registry](#appendix-the-initial-registry).

Versioning works by introducing new fields, never by changing existing ones.

Private fields (under the `x-` namespace) can be added unilaterally; they are
never must-understand, and all tooling must preserve them.

Paths in unit descriptions may be relative to the location of the package
database, using `${pkgroot}`. The package root is not a field: it is determined
by where the database is; readers expand `${pkgroot}` themselves.  
The fields that hold installation directories (`import-dirs`, `library-dirs`,
`data-dir`, etc.) could be left out altogether for units that follow an agreed
directory layout, as `pkg-config` does by deriving paths from a single
`prefix`. This proposal does not define such a layout.

#### Package databases

A package database holds at most one unit description per unit id.

All queries work on **stacks** of package databases: a stack is an ordered list
of package databases, in which a unit description in a later database shadows
any with the same unit id in earlier ones.

### The `hc-pkg` interface

The `describe`, `field` and `register` commands gain a new `--binary` flag,
which tells them to use the binary format specified in
[§ A binary IPC format](#a-binary-ipc-format). Without `--binary`, these
commands keep their current syntax.

`hc-pkg --info` reports the features it supports, as a list of key/value pairs
in the same format as `ghc --info`. Support for the binary format is indicated
by `("Supports binary format","YES")`.

`hc-pkg stamp` reports, for each package database in the stack (specified with
`--global`, `--user` and `--package-db`, as for the query commands), a stamp:
an opaque value that is a pure function of the entire contents of that package
database, and changes whenever they do.

When a command fails, `hc-pkg` exits with a non-zero status and reports the
error on standard error, as it does today. A requested unit id that is not
found is not a failure (see [§ Queries](#queries)).

#### Queries

The `describe` and `field` commands are extended in the following way (only
with ``--binary``):

  - `--deps` extends the selected units with their transitive dependencies,
    across the whole stack of package databases. By default it follows
    `depends`; `--deps=FIELDS` follows the given fields instead, whose values
    must be lists of unit ids. This includes fields that `hc-pkg` does not
    otherwise know.
  - Each unit's must-understand fields are reported (whether selected or not),
    and unknown fields are passed on; the caller decides what to do with them.

Queries using `field` and `describe` are mandated to take time proportional to
the size of the answer, not the size of the overall databases.

The `field` command can take several packages or units (with `--unit-id`),
separated by commas as its fields are, e.g.
`hc-pkg field --unit-id uid1,uid2 fld1,fld2`.  
When certain unit ids are missing, `field` reports them without aborting the
entire query; these unit ids may be directly requested unit ids, or they may be
unit ids reached via `--deps`. This supports asking "which of these are installed?"
in a single query.

For queries involving a large number of unit ids, `hc-pkg` accepts response
files, using `@file` syntax (as GHC does).

#### Registration

`register --binary` takes a list of unit descriptions (see
[§ Messages](#messages)), and registers them atomically: either all of them are
registered, or none are. It stores fields it does not know as-is (including
private fields), and records which fields the message declares must-understand.

A unit description whose unit id is already in the package database replaces
the existing one; other units are left untouched. (`cabal-install` relies on
this to recover from an installation that was interrupted after registering.)

Concurrent registration continues to work without special care by callers.

### A binary IPC format

Messages are encoded in [**deterministically encoded CBOR**](https://www.rfc-editor.org/info/rfc8949/#section-4.2),
with the following encoding written in [CDDL](https://www.rfc-editor.org/rfc/rfc8610).

#### Records

```cddl
unit-description = {
  "id" => unit-id,
  * field-name => any,
}

field-name = text
unit-id    = text
```

  - Fields are ordered by the bytewise lexicographic order of the encoding of
    their field names (shorter names come first).

  - Field values are CBOR data items. As CBOR is self-describing, any reader
    (including `hc-pkg`) can skip, store and pass on fields it does not know
    without knowing their types, and can check that they are deterministically
    encoded. The registry is therefore not limited to a fixed set of types: a
    new field may bring a new type, as long as it has a single, deterministic
    encoding. The registry follows these conventions:

    | Type | Encoding |
    |------|----------|
    | integer, text, byte string, boolean | the corresponding CBOR type |
    | list | array |
    | record | map from member name to value |
    | sum type | singleton map from tag to value |

    Absent fields and record members are left out, never encoded as `null`.

    See [§ Appendix: Backpack](#appendix-backpack) for an example with nested
    records, lists, sum types and optional members.

#### Messages

`hc-pkg register --binary` expects CBOR in the following format:

```cddl
register-input = {
  "units": [* unit-description],
  ? "unit-must-understand": [* field-name],  ; must-understand unit fields
}
```

The "must-understand" list must conform to what the registry says "must-understand"
fields are. These fields need not appear in any record supplied in the message.

`hc-pkg field --binary` (and likewise `describe`) answers with CBOR in the
following format:

```cddl
query-output = {
  "units":   [* unit-result], ; sorted
  "missing": [* text],        ; sorted
}

unit-result = {
  "fields": unit-description,         ; id + selected fields the unit has
  "must-understand": [* field-name],  ; must-understand fields of the unit
                                      ;   (whether selected or not)
}
```

`hc-pkg stamp` returns one line per input database, in input order, each
containing a single stamp (as text).

## Impact

  - A small library implements the binary format, used by both `ghc-pkg` and
    `Cabal`.

  - `ghc-pkg` implements the extended interface (`--binary`, `--deps`, several
    units in `field`, response files, `stamp`, `--info`).

    To answer `field` queries at a cost proportional to the answer, it needs to
    change how it stores package databases, for example by replacing its own
    section of `package.cache` (whose format depends on the version of
    `Cabal-syntax` it was built with) with an indexed one. This is a matter
    private to GHC.

  - Cabal asks `hc-pkg field --binary --deps` for the units it needs, instead of
    reading every unit with `ghc-pkg dump`, and registers units with
    `hc-pkg register --binary`. `Cabal-syntax` needs to pass on fields it does
    not know, for `hc-pkg`'s sake.

    For compilers whose `hc-pkg` does not support the binary format (as
    reported by `hc-pkg --info`), Cabal keeps reading package databases as it
    does today.

  - `cabal-install` asks `hc-pkg field --binary --deps` for fields of the units
    of the packages its solver may need (e.g. those reachable from its targets
    in the source package index), instead of reading every unit.

  - Other Haskell compilers implement the extended interface in their `hc-pkg`;
    how they store their package databases remains up to them.

  - Other tools (Bazel, nix, Buck2) are not broken (they can continue to use
    the textual interface), but can adopt the binary format for its performance
    benefits.

## Benchmarks of the proposed approach

We benchmarked the proposal using the same approach as
[§ Benchmarks: package database reads & writes](#benchmarks-package-database-reads--writes).
Some of the queries required for the steps described in
[§ Planning and executing a build](#planning-and-executing-a-build)
measured as follows:

| Additional units | 1,000 | 2,000 | 4,000 | 8,000 | 16,000 |
|---|---|---|---|---|---|
| (1) Solver query keyed by package name | 2.13 ms | 2.12 ms | 2.13 ms | 2.18 ms | 2.37 ms |
| (2) Are these 28 plan units installed? | 2.03 ms | 2.02 ms | 2.11 ms | 2.03 ms | 2.34 ms |
| (3) Cabal configure query | 2.36 ms | 2.44 ms | 2.95 ms | 2.42 ms | 2.73 ms |
| (4) GHC start-up change: read only closure from pkg db | 136 μs | 142 μs | 149 μs | 156 μs | 184 μs |
| (5) Register a unit | 2.98 ms | 10.7 ms | 22.1 ms | 42.7 ms | 81.1 ms |

The first 3 rows include the overhead of invoking `ghc-pkg` (about 1.5 ms on this
machine). Registration (row 5) remains linear in the size of the database, with
a poor constant factor: `ghc-pkg` rewrites its `package.cache` file on every
insertion, and that file holds every unit description (twice over: once for GHC,
once for `ghc-pkg` itself). A more compact storage format (e.g. keeping
only an index for the necessary queries and moving the rest to cold per-unit
files) could bring this down substantially (in our experiments, 12ms for a
package database with 16,000 extra units).

For reference:

| Additional units |  1,000 | 2,000 | 4,000 | 8,000 | 16,000 |
|---|---|---|---|---|---|
| Today: Cabal configure pkg-db reads | 750 ms | 1.46 s | 2.93 s | 5.47 s | 10.6 s |
| Today: GHC start-up pkg-db reads  | 4.2 ms | 12 ms | 28 ms | 58 ms | 127 ms |
| Today: `ghc-pkg register` | 180 ms | 381 ms | 741 ms | 1.52 s | 2.76 s |
| Today: write `.conf` file and call `ghc-pkg recache` | 646 ms | 1.27 s | 2.45 s | 5.16 s | 10.8 s |

## Alternatives

Instead of continuing to require that Cabal go through `hc-pkg`, we could insist
it have first-class access to the package database, just like the compiler does.
That is, we would require a Haskell library interface for package database queries.

This presents several substantial advantages:

  - It would be faster than out-of-process calls to `hc-pkg`.
  - A common library serves all compilers and Cabal alike, sharing the
    implementation across the ecosystem instead of confining it to individual
    compiler implementations.

The major downside is that, instead of only requiring committing to an IPC format,
it requires the entire ecosystem to commit to an on-disk representation for
package databases. This reverses a central decision of the original Cabal
proposal, which was careful to make the on-disk package database format a matter
private to each compiler. Moreover, the format would need to be sufficiently
standardised for non-Haskell tooling to be able to read package databases
written in that format. Alternatives considered for such an on-disk format:

  - **CBOR**. Works well as an IPC format, less so as a database format, because
    it stores data row-by-row. It would need separate indices to speed up
    queries.
  - **Apache Arrow**. Works both as an IPC format and a database format. Uses
    columnar storage which supports fast selective queries. A bit more complex,
    and doesn't have a good story for concurrent writes (we would need something
    like [Delta Lake](https://delta.io/),
    [git](https://git-scm.com/),
    [Iceberg](https://iceberg.apache.org/), or
    [Lance](https://docs.rs/lance/latest/lance/):
    immutable files, an append-only log of atomic commits, and periodic compaction).
  - **SQLite**. A database format, not an IPC format. Works well for concurrent
    writers, but lacks reproducibility (the bytes depend on the order in which
    rows were inserted).

## Extensions

### Persistent worker

`hc-pkg` could function as a persistent worker, through which tools communicate
via a pair of handles passed to it at startup, using the same binary format.
This amortises the process invocation cost, which matters most for build plans
with many small units (and on Windows where process invocations are expensive).

In this mode, `hc-pkg` could also notify its caller whenever one of the package
databases it was given changes, sending the new stamp. This serves long-running
tools (e.g. IDEs), which would otherwise have to poll `hc-pkg stamp`.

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

## Appendix: Backpack

With Backpack, units become recursive: an instantiated unit fills each of its
module holes with a module of another unit, which may itself be instantiated.

For example, consider an indefinite unit `p` with three module holes, `A` `B`
and `C`. A possible instantiation might look like
`p[A=text-2.1:Data.Text,B=<B>,C=q[D=<D>]:M]`:

  - `A` is filled with `Data.Text` from the `text-2.1` unit,
  - `B` is left unfilled,
  - `C` is filled with the module `M` of the instantiation `q[D=<D>]`.

A unit is either definite (like `text-2.1`) or an instantiated unit
(like `q[D=<D>]`):

```cddl
; a sum type
unit = { "definite"     => unit-id }
     / { "instantiated" => instantiated-unit }
```

An instantiated unit consists of an indefinite unit (that is, a unit that
contains module holes) together with a list of how its module holes are filled:

```cddl
instantiated-unit = {
  "instance-of"    => unit-id,
  "instantiations" => [* instantiation],
}

instantiation = {
  "hole"   => module-name,
  "module" => module,
}

module-name = text
```

Module holes left unfilled are represented as modules without a unit:

```cddl
module = {
  "name"   => module-name,
  ? "unit" => unit,        ; a module without a unit stands for a module hole
}
```

so that `D=<D>` is represented as `{ "hole": "D", "module": { "name": "D" } }`.

Putting it all together, the unit `p[A=text-2.1:Data.Text,B=<B>,C=q[D=<D>]:M]`
is encoded as (in
[CBOR diagnostic notation](https://www.rfc-editor.org/rfc/rfc8949#section-8)):

```cbor
{ "instantiated":
  { "instance-of": "p"
  , "instantiations":
    [ { "hole": "A"
      , "module": { "name": "Data.Text"
                  , "unit": { "definite": "text-2.1" } } }
    , { "hole": "B"
      , "module": { "name": "B" } }
    , { "hole": "C"
      , "module":
        { "name": "M"
        , "unit":
          { "instantiated":
            { "instance-of": "q"
            , "instantiations":
                [ { "hole": "D"
                  , "module": { "name": "D" } }
                ] } } } }
    ] } }
```

These types appear in two fields of the
[registry](#appendix-the-initial-registry):

```cddl
instantiated-with = [* instantiation]
exposed-modules   = [* exposed-module]

exposed-module = {
  "name"       => module-name,
  ? "reexport" => module,       ; is this a re-export of another module?
}
```

## Appendix: the initial registry

Types are written in [CDDL](https://www.rfc-editor.org/rfc/rfc8610), using
`unit-id` from [§ Records](#records), `exposed-module` and `instantiation` from
[§ Appendix: Backpack](#appendix-backpack), and the following:

```cddl
path           = text      ; may start with ${pkgroot}
module-name    = text
version        = [+ uint]  ; e.g. [9, 14, 2] for 9.14.2
abi-hash       = bstr
abi-dependency = { "unit" => unit-id, "abi" => abi-hash }
```

| Field | Type | Field absent = ? | Meaning |
|---|---|---|---|
| `id` | `unit-id` | (required) | The unit id. |
| `name` | `text` | unknown | Name of the package the unit belongs to. |
| `version` | `version` | unknown | Version of the package the unit belongs to. |
| `lib-name` | `text` | the main library | Name of the sub-library within its package. |
| `indefinite` | `bool` | `false` | **Must-understand.** Whether the unit has module holes. |
| `instantiated-with` | `[* instantiation]` | not instantiated | **Must-understand.** The unit's module holes and how each is filled (if at all). |
| | | | |
| `depends` | `[* unit-id]` | no dependencies | See below. |
| `abi` | `abi-hash` | unknown | ABI hash of the unit's compiled code. |
| `abi-depends` | `[* abi-dependency]` | not recorded | ABI hash of each dependency, as it was when the unit was compiled against it. |
| | | | |
| `exposed` | `bool` | `false` | Whether the unit is in scope without being requested explicitly (e.g. without `-package`). |
| `visibility` | `"public" / "private"` | `"public"` for a main library, `"private"` for a sub-library | Whether units of other packages may depend on the unit. |
| `exposed-modules` | `[* exposed-module]` | none | Exposed modules, including re-exports. |
| `hidden-modules` | `[* module-name]` | none | Hidden modules. |
| `trusted` | `bool` | `false` | Whether the unit is trusted, in the sense of Safe Haskell. |
| | | | |
| `import-dirs` | `[* path]` | none | Directories holding the unit's interface files. |
| `hs-libraries` | `[* text]` | none | Names of the unit's own libraries. |
| `library-dirs` | `[* path]` | none | Directories holding the unit's libraries, and those of `extra-libraries`. |
| `library-dirs-static` | `[* path]` | same as `library-dirs` (?) | Like `library-dirs`, used when linking statically. |
| `dynamic-library-dirs` | `[* path]` | same as `library-dirs` (?) | Like `library-dirs`, for dynamic libraries. |
| `bytecode-library-dirs` | `[* path]` | same as `library-dirs` | Like `library-dirs`, for bytecode libraries. |
| `data-dir` | `path` | no data files | Directory holding the unit's data files. |
| | | | |
| `extra-libraries` | `[* text]` | none | Names of foreign (e.g. C) libraries to link with. |
| `extra-libraries-static` | `[* text]` | none (?) | Replaces `extra-libraries` when linking statically. |
| `extra-ghci-libraries` | `[* text]` | same as `extra-libraries` | Replaces `extra-libraries` when loading the unit into an interpreter (e.g. GHCi). |
| `include-dirs` | `[* path]` | none | Directories to search for the C header files in `includes`. |
| `includes` | `[* text]` | none | C header files to include when compiling C code that uses the unit. |
| `cc-options` | `[* text]` | none | Options to pass to the C compiler when compiling C code that uses the unit. |
| `cxx-options` | `[* text]` | none | Like `cc-options`, for the C++ compiler. |
| `ld-options` | `[* text]` | none | Options to pass to the linker when linking with the unit. |
| `frameworks` | `[* text]` | none | macOS frameworks to link with. |
| `framework-dirs` | `[* path]` | none | Directories to search for `frameworks`. |
| | | | |
| `haddock-interfaces` | `[* path]` | no documentation | Haddock interface files of the unit. |
| `haddock-html` | `[* path]` | no documentation | Locations of the unit's HTML documentation. |
| | | | |
| `license` | `text` | `NONE` | SPDX license expression of the package. |
| `author`, `category`, `copyright`, `description`, `homepage`, `maintainer`, `package-url`, `stability`, `synopsis` | `text` | unknown | Free text, from the package description. |

Some fields of the textual format are deliberately left out of the registry:

  - `name` in the textual format is the *munged* package name (e.g.
    `z-p-z-sub` for the sub-library `sub` of `p`), with `package-name`
    giving the actual package name for sub-libraries only. The registry's
    `name` is always the package name, and `lib-name` names the sub-library;
    the munged name can be computed from them.
  - `key`: a legacy copy of `id`, for GHC 7.10.
  - `hugs-options`: no longer supported.
  - `pkgroot`: not a field (see [§ Unit descriptions](#unit-descriptions)).

`depends` must list every unit whose interface files or libraries are needed
to compile against the unit or to link with it. Units used only to build the
unit (such as those used only by its Template Haskell splices or as compiler
plugins) need not be listed. Listing every dependency declared in the package
description, as writers do today, is a valid over-approximation.
