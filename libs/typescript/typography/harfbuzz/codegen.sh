#!/usr/bin/env bash
set -e

# --- [COMPOSITION] ----------------------------------------------------------------------

work=${ mktemp -d;}
trap 'rm -rf -- "${work}"' EXIT
git --no-advice clone --quiet --depth 1 --revision 2c6aa35a4140e067767e0e72970a553af1c9dc39 \
    --recurse-submodules --shallow-submodules https://github.com/harfbuzz/harfbuzzjs.git "${work}"
git -C "${work}" apply <bindings.patch
awk -v work="${work}" '{ print >>(work "/" FILENAME) }' config-override*.h
ln -s "${PWD}/node_modules" "${work}"
make --jobs --directory "${work}" --old-file node_modules
rm -rf -- dist
mv "${work}/dist" .
