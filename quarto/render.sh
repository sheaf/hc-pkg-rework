#!/bin/sh
set -eu
cd "$(dirname "$0")"
nix shell nixpkgs#quarto --command sh -c "quarto render pkg-spec-section3.qmd && quarto render index.qmd"
