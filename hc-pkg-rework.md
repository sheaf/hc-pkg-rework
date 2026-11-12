# A binary format for installed package descriptions

TODO: overly focused on "binary format" when the real issue is providing Cabal a
first-class way to read the data, which is not just about text slowness but
also about support for selective queries.


## Summary

The Cabal specification defines the *installed package description* (or IPD) as
the way for the build system to tell the compiler which libraries are available.
What it describes is nowadays called a *unit* (as it is not a package in Cabal's
sense), so in this document we will call these **unit descriptions** (UD).

The specification only defines a common textual format. That is adequate for
registering individual units, but not for reading thousands of unit
descriptions on every build.

We propose extending the specification with a binary format for unit
descriptions. `ghc-pkg` would write all unit descriptions in package databases
in this format, and Cabal would read them from there directly, through a small
library, without invoking `ghc-pkg` and without using a textual encoding,
mirroring how GHC reads package databases today.


TODO: add a section that is clear about what the Cabal specification says
and how it leaves compilers free to do their own thing subject only to the
requirement of the `hc-pkg` interface (e.g. MicroHs, which only has separate
packages and no overarching database file.)

## Status quo

To build a package `q` that depends on `p`, after `p` has already
been installed, we proceed as follows:

TODO: rephrase this more abstractly in a way that it only says things that are
true for both the Setup CLI and the in-library interface. Limitations of the Setup
CLI shouldn't be driving the proposal.

  - We configure `q` using Cabal, e.g. `./Setup configure`. This runs
    `ghc-pkg dump` (on whichever package databases have been specified, such as
    the `cabal-install` store) which returns the description of every unit in
    those databases, solely to find the one for `p`.
  - We build `q` using Cabal: `./Setup build`. While doing so, Cabal may
    consult `p`'s unit description. Mainly though, it invokes GHC with
    appropriate `-package-db` and `-package-id p-xyz` arguments.
    - When GHC builds `q`, it reads the `package.cache` files of the relevant
      package databases to find information about `p` (e.g. its exposed modules).
      GHC does not invoke `ghc-pkg` at any point, nor does it read any of the
      package database `.conf` files.
  - Once `q` is built, Cabal registers it into some package database
    (`./Setup register`). (In practice, it does so by rendering an
    `InstalledPackageInfo` to text, and then either piping it to
    `ghc-pkg register` or writing `q-abc.conf` file directly and then
    calling `ghc-pkg recache`.)
    - `ghc-pkg` updates the package database by parsing the `.conf` files,
      and then rewrites the `package.cache` file.

Three programs deal with unit descriptions, and they all interact differently
with the package database:

  - `ghc-pkg` manages the package database: it registers units and answers
    queries about them.
  - `ghc` reads the database itself each time it runs, without going through
    `ghc-pkg`.
  - `Cabal` does not read the database. It obtains unit descriptions by asking
    `ghc-pkg`, going through text.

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
still forced to interact with package databases via text.


TODO: the two sections are complementary, not "one follows from the other":

  - No proper rules for changing unit descriptions (the history).
    This would need to change for the textual format as well, presumably.
  - Cabal has no proper read path (the benchmark data).

## Benchmark data

TODO: change this to be like the prototypes where we measure directly the
cost of the actual interaction with the package database. We can also provide
some numbers of what the cost is nested inside (to see how much it costs proportionally) but the main numbers should be focused to exactly what is under
investigation.

The following benchmark data paints a stark picture of how well the status quo
works for GHC and for Cabal.  
In every column the work is the same (compiling one module or configuring a
single package, with a fixed set of dependencies), but performed against a
package database of varying size.

<!-- 
(TODO: link to repo for reproducibility, which
should explain the two low-hanging fixes already applied to `ghc-pkg` to make
the comparison fairer)
-->

| GHC | 1,000 units | 2,000 units | 5,000 units | 10,000 units | 20,000 units |
|---|---|---|---|---|---|
| `ghc -c` | 128 ms<br>80 MB | 188 ms<br>137 MB | 375 ms<br>310 MB | 733 ms<br>599 MB | 1.59 s<br>1.2 GB |
| of which reading package databases | 4.5 ms (3%)<br>24 MB (30%) | 11 ms (6%)<br>46 MB (34%) | 35 ms (9%)<br>113 MB (36%) | 67 ms (9%)<br>224 MB (37%) | 146 ms (9%)<br>446 MB (38%) |

| Cabal | 1,000 units | 2,000 units | 5,000 units | 10,000 units | 20,000 units |
|---|---|---|---|---|---|
| `Setup configure` | 1.27 s<br>4.6 GB | 1.94 s<br>8.9 GB | 3.88 s<br>21.6 GB | 7.17 s<br>42.7 GB | 13.5 s<br>85.0 GB |
| of which `ghc-pkg` rendering UDs as text | 284 ms (22%)<br>1.5 GB (33%) | 565 ms (29%)<br>3.0 GB (33%) | 1.36 s (35%)<br>7.3 GB (34%) | 2.65 s (37%)<br>14.6 GB (34%) | 5.57 s (41%)<br>29.1 GB (34%) |
| of which Cabal parsing that text | 435 ms (34%)<br>2.9 GB (63%) | 830 ms (43%)<br>5.7 GB (64%) | 2.03 s (52%)<br>14.0 GB (65%) | 4.15 s (58%)<br>27.9 GB (65%) | 7.67 s (57%)<br>55.7 GB (66%) |

The absolute figures don't matter much (they depend on the machine); what's
important here are the asymptotics and the relative cost of reading from package
databases.

`ghc -c` slows down as the package database grows, but reading the database
accounts for at most 10% of that runtime. The rest is GHC building its [`UnitState`](https://gitlab.haskell.org/ghc/ghc/-/blob/19ff36f2aede0ca2e554016ff22c71e73aa9803b/compiler/GHC/Unit/State.hs#L355)
from every unit up front (including hidden units), which is not our concern here.

The central observation is how much more Cabal pays than GHC to read the same
information from the package database: at 20,000 units, GHC spends 146 ms and
446 MB reading the databases, while Cabal spends 13 s and 85 GB (!),
and nearly all of it is for irrelevant units (that the package does not depend
on).

To solve this, we propose to store descriptions in a binary format that Cabal
can read directly, without going via `ghc-pkg`.  
The main constraint is that any format meant to last must account for how unit
descriptions change in practice.

## History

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
| Structure added | [`extra-ghci-libraries`](https://github.com/haskell/cabal/commit/b0593259ad4df9eacbe92f8cff6c2158776cf068) (2006), [`synopsis`](https://github.com/haskell/cabal/commit/0cfef5e21242e89a08747e721b0f584f0e0da450) (2011), [`trusted`](https://github.com/haskell/cabal/commit/31fce20bf6a0191e26e640d1c464deea00c8ac4d) (2011), [`data-dir`](https://github.com/haskell/cabal/commit/7fa8f88413c10af130029d959595c54b959da52c) (2014), [`pkgroot`](https://github.com/haskell/cabal/commit/b9c698eaa2d736be189940b8d3f4895c6f8f3c38) (2014), [`abi`](https://github.com/haskell/cabal/commit/b083151f2a01ad7245f21502fd20f21189ab7665) (2015), [`dynamic-library-dirs`](https://github.com/haskell/cabal/commit/d2da65587b153df69bb9cdb6aeccc46f2b52fba8) (2016), [`abi-depends`](https://github.com/haskell/cabal/commit/b45332b254b523c568861cf1f48185d8b305a385) (2016; its values are pairs), [`package-name` and `lib-name`](https://github.com/haskell/cabal/commit/14b7cf16fe75de60dbbd16e0cded79c58b554dfd) (2017), [`cxx-options`](https://github.com/haskell/cabal/commit/23d8dcd3a709ef163bf917443ac47092a1ec79a6) (2018), [`visibility`](https://github.com/haskell/cabal/commit/9f2867c2123efb4255c6ebf67ac5ea6f346719a9) (2018), [`library-dirs-static` and `extra-libraries-static`](https://github.com/haskell/cabal/commit/bf32602db5770a312fe632b997ff9b7c7e4d0329) (2019), [`bytecode-library-dirs`](https://github.com/haskell/cabal/commit/11e3a109c9f9fb3ff99576e7a87dc1c6b8fb66be) (2025).<br>Also: `license` [became an SPDX expression](https://github.com/haskell/cabal/commit/ffbfafd6a0b5ee2558914bb792a9b6e5baf0aaba) (2017) | [`abi-depends`](https://gitlab.haskell.org/ghc/ghc/-/commit/ee4e1654c31b9c6f6ad9b19ece25f040bbbcbd72) and [`dynamic-library-dirs`](https://gitlab.haskell.org/ghc/ghc/-/commit/f41a8a369796985a75dd618b969292e1e7033112) (8.2); [bytecode library directories](https://gitlab.haskell.org/ghc/ghc/-/commit/8f9ae3397dbcbb4b0bd7a574ffc6b1fbaa137b6c) and [static library fields](https://gitlab.haskell.org/ghc/ghc/-/commit/1ac1a54108cc20a55acfb3ff722bc10593ab965b) (10.0) |
| Structure removed | `hugs-options`, no longer in the type but [still accepted by the parser](https://github.com/haskell/cabal/blob/8d1f5a33662be0db0654061fb53fb00e3f4417e0/Cabal-syntax/src/Distribution/Types/InstalledPackageInfo/FieldGrammar.hs#L81) | none |
| Property added | module names [typed as `ModuleName`](https://github.com/haskell/cabal/commit/fa5be93f1457e8b4addd9eba8be77bdaccf396fc) (2015) | none |
| Property removed | Every item of `depends` is a package name and version: [`id` added, and `depends` changed from package ids to installed package ids](https://github.com/haskell/cabal/commit/b1d6a488a8ed68d84c6967f6e4ff733f66827e34) (2009).<br>Every item of `exposed-modules` is a plain module name: entries [gained re-export targets](https://github.com/haskell/cabal/commit/1f8a0a20c7a010b50fbafc0effde9bcd663d8716) (2014). | At most one entry per package name and version: [`ghc-pkg --enable-multi-instance`](https://gitlab.haskell.org/ghc/ghc/-/commit/dd3a7245d4d557b9e19bfa53b0fb2733c6fd4f88) (7.10) |
| Meaning changed | How a package is identified: package keys, component ids and unit ids, [2014](https://github.com/haskell/cabal/commit/41610a0b5ae80067a836d8dd0f6640f320aaf1d9), [2015](https://github.com/haskell/cabal/commit/b083151f2a01ad7245f21502fd20f21189ab7665), [2016](https://github.com/haskell/cabal/commit/ef41f44e060ba4a8333d99c7b4c8fa741c4b8fab) | Package keys [replaced by unit ids](https://gitlab.haskell.org/ghc/ghc/-/commit/b92a51f5e235fc22a9ae0d76735b50f095665fb7) (8.0) |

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

The textual format never properly accounted for these breakages: at best, an
older reader got a warning (and not even that for the `depends` (2009) change), but
then carried on and misread. Of course, no format can make an older reader
understand a genuinely new concept, but we can at least stop a reader before it
blunders on.

## Requirements

From the above analysis we derive the following requirements.

### Compatibility requirements

  - A reader can tell when a unit description relies on something it does not
    understand, so that it knows not to proceed. No risk of silently
    misinterpreting the data.

  - A new field (however its values are represented) needs a release only of
    the tool that wants this field. No coordination required between e.g. GHC
    and Cabal.

  - Internal details about how any particular tool represents unit descriptions
    must not require changes to the format.

### Compiler requirements

  - The compiler can store private information into the database in whichever
    format it likes, so that it can implement any optimisations it wants for
    its own access patterns.

### Cabal requirements

  - Selective access. Cabal must be able to obtain the unit descriptions of
    the dependencies of a unit, without paying for a large package database
    containing numerous irrelevant unit descriptions.

  - No external process invocation required for read-only queries; it
    should be done by an in-library call.  
    This in turn means the library must have only `boot` package dependencies
    and build with every GHC version that Cabal supports.

### Build tool requirements

  - Support for concurrent reads and writes; atomicity of updates.

  - Support for read-only package databases.

  - Can query a few fields from every unit in the package database.

  - Can watch a single file to learn that a database changed.

    TODO: "file" is wrong here, but there does need to be a way to be notified
    of changes.

  - Non-Haskell users (Bazel, nix, Buck2) should be able to adapt to the new
    format without particular difficulties. (They should not *need* to adapt;
    it's opt-in for performance reasons.)

  - Reproducibility: a given set of UDs should always result in the same bytes
    on disk.

### General requirements

- Existing released tools must keep working. This includes GHC (and other
  Haskell compilers), Cabal, `cabal-install`, other build tools (Bazel, nix,
  Buck2).

- For performance reasons, it should be possible to add indexes to a database
  later without breaking existing readers. Examples:

    - GHC asks "which units provide module `M`", which wants an index from
      module to unit.
    - `cabal-install` reads a few fields from every unit, which wants those
      fields stored as database columns.

## Proposal

TODO: clearly delineate the abstract specification (not tied to any compiler)
from the rest (e.g. the parts that explain how GHC, ghc-pkg, Cabal etc may adapt).


Not written yet, but roughly:

  - A package database format which supports separate sections (either within
    a single file or in multiple files), containing at least:
      - a public section containing unit descriptions
      - some kind of "index" section to speed up Cabal's selective queries.
    Compilers remain free to have their own private sections.

  - Each unit description is specified by field/value pairs, in which:
    - fields are identified by name, with the same names as the textual format;
    - all fields are optional, in the sense that writers may leave any of them out;
    - a writer can mark a field as one that readers must understand, so that a
      reader which sees a field it does not understand knows not to proceed.

  - A Haskell library implementing the format which does not know about any
    specific field names.

  - Some shared registry for fields that everyone agrees on. Once a field is
    introduced, its meaning becomes set in stone. Versioning works by introducing
    new fields instead of changing existing fields.
  
    Private fields are another matter and can be added unilaterally
    (e.g. `x-...` fields in Cabal), although this will require a change to
    `Cabal-syntax` to pass on fields it does not know for `ghc-pkg`'s sake.

Users:

  - `ghc-pkg` imports the library and uses it to write descriptions and to read
    them back.

  - `Cabal` uses it to read descriptions directly.

  - `ghc` is free to use it or not. (Probably it won't: it'll want to use its
    own private section.)

  - Other tools (Bazel, nix, Buck2) are not broken (they can continue to use
    the textual interface), but can adapt to the new format for its performance
    benefits.

The main questions are:

  - Everything in one file or in multiple files?
  - Which encoding to use?

Approaches I have considered, most plausible first:

  - Store unit descriptions in plain CBOR with the following encoding:

      - An index (map from unit id to the position and length of its unit
        description).
      - One big CBOR bytestring holding all the data, with each unit description
        being a CBOR encoded value.

    CBOR is a standard with libraries in most languages. Values can be nested,
    which covers everything in the history above, including recursive unit ids.

    The downside is that we still need to read the full index for selective
    queries; see "Prototypes" below for some numbers.

    We can do this either with a single `package.cache` file (containing GHC's
    section followed by CBOR), or a separate file that is fully CBOR.

    `cborg` is already written and might just be lean enough to be able to
    become a boot package, so this makes it the most attractive to me.

  - Store unit descriptions in a separate file in the [Apache Arrow](https://arrow.apache.org/)
    format, as a single table:
      - One row per unit, sorted by unit id.
      - One named column per field:
        - A text field is an array of offsets into a shared buffer of bytes.
        - A list-valued field is an array of offsets into a column of strings.
      - A field can be omitted by using the separate "null" bitmap.
      - Use column annotations to indicate "must understand" fields.
      - Values cannot be recursive, so a Backpack unit id with instantiations
        would be stored as text.

    A reader finds a unit by binary search on the unit id column and reads the
    fields it wants directly from the arrays, with nothing to decode and no
    index to load. Reading a few fields of every unit touches only those columns

    Arrow is another well-supported published format, so we can rely on it.
    However, there's no existing Haskell implementation.

  - Use a separate SQLite database alongside `package.cache`.

    SQLite is widely supported and it handles locking well, but it seems like a
    heavy dependency for Cabal to take on (realistically, GHC would continue to
    use its private file).

  - Use a single file and remove the compiler private section entirely by using
    an in-place format such as Cap'n Proto or FlexBuffers; these should be fast
    enough to make GHC's private section redundant.

    This seems too complex and also a heavy dependency for GHC.

## Prototypes

I asked Claude to prototype the CBOR and Apache Arrow approaches. Rough
numbers that came out, using a package database with 20,000 units:

  - Typical Cabal query: "given 345 unit ids, read off these 10 fields from each of them."
    - Today (via text): 290ms/1.7GB (asuming we make it possible for Cabal
      to only ask for certain units, which `ghc-pkg` doesn't support today)
    - CBOR 4ms/25MB (2.6ms/8MB with a searchable index)
    - Apache Arrow 0.3ms/1.6MB

  - Typical `cabal-install` query: read these 4 fields of every unit in the
    package database.
    - Today (via text): 13.2s/85GB
    - CBOR 49ms/187MB (31ms/172MB with a searchable index)
    - Apache Arrow 3.4ms/36MB
