#!/bin/sh
set -eu
cd "$(dirname "$0")"
rustc --edition=2021 --crate-type=cdylib --target wasm32-unknown-unknown -C opt-level=z -C panic=abort -C strip=symbols routing.rs -o ../Extension/routing.wasm
