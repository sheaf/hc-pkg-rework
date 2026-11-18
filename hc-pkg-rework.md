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
  - There is no means of recording that a unit has been built in an additional
    way (e.g. profiling) since it was first registered.

We propose an extension to `hc-pkg` with selective queries and a new binary IPC
format, define a shared registry that specifies a stable meaning for each field
of a unit description, and provide a mechanism for registering additional ways.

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

## Ways

A unit can be compiled in several *ways*, such as "profiling" or "dynamic". Code
compiled in one way can only be used together with code compiled in the same
way: building `q` with profiling requires `p` to have been built with profiling
as well.

What complicates things is that the ways of a unit are seldom all needed from
the start. Typically, everything is first built in the vanilla way, and
profiling is only asked for later on. At that point, the least amount of work
would be to build all libraries in the profiling way, while continuing to use
the already-built vanilla libraries. This is not possible today, for two reasons:

  - When a unit is registered, its unit description does not say which ways the
    unit was built with. The compiler finds that out by looking for the files of
    the way it needs. There is no means of recording that another way has been
    built since.  
    `cabal-install` instead computes unit ids that depend on which ways were
    requested, as well as on the unit ids of dependencies. Asking for
    profiling thus gives a new unit id to every unit involved, and each of
    these new units is built in full: its non-profiling libraries, which
    already exist under the old unit id, are compiled and stored a second
    time alongside the profiling ones.

  - A unit description has a single `abi` field, yet the ABI of a unit can
    differ from one way to another (e.g. profiling with automatically added
    cost centres changes it). Cabal arbitrarily chooses the value of the `abi`
    field from one of the ways that were built.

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

  - Recording that an additional way of a unit has been built must leave
    everything already in the package database untouched, including when
    several builds do so at the same time.

  - Registering a unit is cheap compared to building it, even in large
    package databases.
    (Sub-linear registration, i.e. $o(n)$ in the size of the database, is not
    a hard requirement.)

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
      - way descriptions, recording the ways each unit has been built in;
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

#### Way descriptions

A way description consists of:

  - the unit id of the unit it belongs to,
  - the way, as text chosen by the compiler and only ever compared for
    equality (e.g. `"p"` for profiling, `"p_dyn"` for profiling dynamic, an
    empty string for the vanilla way),
  - field/value pairs, with fields defined by the registry under the same
    rules as the fields of unit descriptions. The registry initially defines
    two such fields: `abi` (the ABI hash of the unit in that way) and
    `abi-depends` (the ABI hash of each dependency, built in the same way).

The `abi` and `abi-depends` fields of unit descriptions are superseded by the
corresponding fields of way descriptions. They remain in the registry for the
benefit of existing readers; writers continue to fill them in as today for the
benefit of such readers.

#### Package databases

A package database holds at most one unit description per unit id, and at most
one way description per unit id and way.

All queries work on **stacks** of package databases: a stack is an ordered list
of package databases, in which a unit description in a later database shadows
any with the same unit id in earlier ones (including all of its way descriptions).

### The `hc-pkg` interface

The `describe`, `field` and `register` commands gain a new `--binary` flag,
which tells them to use the binary format specified in
[§ A binary IPC format](#a-binary-ipc-format). Without `--binary`, these
commands keep their current syntax.

`hc-pkg --info` reports the features it supports, as a list of key/value pairs
in the same format as `ghc --info`. Support for the binary format is indicated
by `("Supports binary format","YES")`.

`hc-pkg stamp` reports, for each package database in the stack (specified with
`--global`, `--user` and `--package-db`, as for the query commands), a stamp,
which is an opaque value that changes whenever any unit description or way
description in that database changes. Each stamp is a pure function of the
contents of its package database.

When a command fails, `hc-pkg` exits with a non-zero status and reports the
error on standard error, as it does today. A requested unit id that is not
found is not a failure (see [§ Queries](#queries)).

#### Queries

The `describe` and `field` commands are extended in the following way (only
with ``--binary``):

  - `--deps` extends the selected units with their transitive dependencies
    (following `depends` across the whole stack of package databases).
  - Each unit's must-understand fields are reported (whether selected or not),
    and unknown fields are passed on; the caller decides what to do with them.
  - `field` is extended with `--ways` to list the ways each unit has been built in;
    the syntax `--ways=FIELDS` allows selecting specific fields; `describe`
    outputs the full way descriptions.

Queries using `field` and `describe` are mandated to take time proportional to
the size of the answer, not the size of the overall databases.

The `field` command can take several packages or units (with `--unit-id`),
separated by commas as its fields are, e.g.
`hc-pkg field --unit-id uid1,uid2 fld1,fld2`.  
When certain unit ids are missing, `field` reports those without aborting the
entire query. (This supports asking "which of these are installed?" in a single
query.)

For queries involving a large number of unit ids, `hc-pkg` accepts response
files, using `@file` syntax (as GHC does).

#### Registration

`register --binary` takes unit descriptions and way descriptions together (see
[§ Messages](#messages)), and registers them atomically: either all of them are
registered, or none are. It stores fields it does not know as-is (including
private fields), and records which fields the message declares must-understand.  
Way descriptions are always registered in the same package database as the unit
they are for.

Concurrent registration continues to work without special care by callers;
registering a way that is already registered is an error if the new record is
not identical to the previously inserted one.

Regardless of whether the binary format is used:
  - `unregister` on a unit also removes all of its way descriptions;
  - `expose`, `hide` and `trust` preserve the way descriptions of a unit;
  - registering a unit with `register` or `update` removes any pre-existing way
    descriptions of that unit.

### A binary IPC format

Messages are encoded in [**deterministically encoded CBOR**](https://www.rfc-editor.org/info/rfc8949/#section-4.2),
with the following encoding written in [CDDL](https://www.rfc-editor.org/rfc/rfc8610).

#### Records

```cddl
unit-description = {
  "id" => unit-id,
  * field-name => any,
}

way-description = {
  "id"  => unit-id,
  "way" => text,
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
  "ways":  [* way-description],
  ? "unit-must-understand": [* field-name],  ; must-understand unit fields
  ? "way-must-understand":  [* field-name],  ; must-understand way fields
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
  ? "ways": { * text => way-result }, ; only with 'describe' or 'field --ways'
}

way-result = {
  "fields": { * field-name => any },  ; selected fields of the way (minus id/way)
  "must-understand": [* field-name],
}
```

`hc-pkg stamp` returns one line per input database, in input order, each
containing a single stamp (as text).

## Impact

  - A small library implements the binary format, used by both `ghc-pkg` and
    `Cabal`.

  - `ghc-pkg` implements the extended interface (`--binary`, `--deps`, several
    units in `field`, `--ways`, response files, `stamp`, `--info`), and
    records way descriptions.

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

    As way descriptions record which ways each unit has been built in, it can
    also stop making unit ids depend on the ways requested, so that asking for
    profiling only builds the profiling way of each unit (see [§ Ways](#ways)).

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

`hc-pkg` could function as a persistent worker, through which tools communicate
via a pair of handles passed to it at startup, using the same binary format.
This amortises the process invocation cost, which matters most for build plans
with many small units (and on Windows where process invocations are expensive).

In this mode, `hc-pkg` could also notify its caller whenever one of the package
databases it was given changes, sending the new stamp. This serves long-running
tools (e.g. IDEs), which would otherwise have to poll `hc-pkg stamp`.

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

These types appear in two fields of the registry:

```cddl
instantiated-with = [* instantiation]
exposed-modules   = [* exposed-module]

exposed-module = {
  "name"       => module-name,
  ? "reexport" => module,       ; is this a re-export of another module?
}
```
