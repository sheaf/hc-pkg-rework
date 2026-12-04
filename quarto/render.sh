#!/bin/sh
set -eu
cd "$(dirname "$0")"
nix shell nixpkgs#quarto --command quarto render pkg-spec-section3.qmd
