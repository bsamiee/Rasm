#!/usr/bin/env bash
set -euo pipefail

# --- [COMPOSITION] ----------------------------------------------------------------------

work=${ mktemp -d;}
trap 'rm -rf -- "${work}"' EXIT
git -c advice.detachedHead=false clone --quiet --depth 1 --revision 2c6aa35a4140e067767e0e72970a553af1c9dc39 \
    --recurse-submodules --shallow-submodules https://github.com/harfbuzz/harfbuzzjs.git "${work}"
git -C "${work}" apply <bindings.patch
awk -v work="${work}" '{ print >>(work "/" FILENAME) }' config-override*.h
make --jobs --directory "${work}" harfbuzz harfbuzz-subset
ln -s "${PWD}/node_modules" "${work}"
env -C "${work}" tsdown
rm -rf -- dist
mv "${work}/dist" dist
