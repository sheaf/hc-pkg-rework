# `hc-pkg` proposal

This repository hosts a Cabal proposal for reworking `hc-pkg` to better suit the
needs of the Cabal library, of `cabal-install`, and of other build tools.

The main goal of this proposal is to allow these tools to efficiently query
package databases. Today, these tools suffer from being forced to go through
very slow queries (compared to GHC); see the proposal for benchmarks (both
before and after).

Links:
  - [Proposal](https://sheaf.github.io/hc-pkg-rework/)
  - [Proposed changes to the Cabal specification](https://sheaf.github.io/hc-pkg-rework/quarto/pkg-spec-section3.html)
