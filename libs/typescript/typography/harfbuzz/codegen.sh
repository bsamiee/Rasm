#!/usr/bin/env bash
set -e

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -x node_modules/.bin/tsdown ]] || {
    printf '%s\n' 'Run the locked workspace dependency setup before codegen.' >&2
    exit 69
}
mkdir -p .cache
work=${ mktemp -d "${PWD}/.cache/codegen.XXXXXXXX";}
trap 'rm -rf -- "${work}"' EXIT
git --no-advice clone --quiet --depth 1 --revision 2c6aa35a4140e067767e0e72970a553af1c9dc39 \
    --recurse-submodules --shallow-submodules https://github.com/harfbuzz/harfbuzzjs.git "${work}"
git -C "${work}" apply "${PWD}/bindings.patch"
work="${work}" awk '{ print >>(ENVIRON["work"] "/" FILENAME) }' config-override*.h
ln -s "${PWD}/node_modules" "${work}"
make --jobs --directory "${work}" --old-file node_modules
mkdir -p dist
mv --exchange --no-copy -T -- "${work}/dist" dist
