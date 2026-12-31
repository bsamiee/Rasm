{
  carapace,
  jq,
  runCommand,
}:

# --- [COMPOSITION] ----------------------------------------------------------------------

runCommand "carapace-exports-${carapace.version}"
  {
    nativeBuildInputs = [
      carapace
      jq
    ];
    env.CARAPACE_BRIDGES = "";
  }
  ''
    export HOME=$PWD/home
    mkdir -p home "$out/programs"
    carapace --list | jq --arg version "$(carapace --version)" '{$version, completers: .}' >"$out/release.json"
    jq --raw-output0 '
      .completers | to_entries[] | .key as $name | [.value[].group | select(. != "bridge")] | select(length > 0)
      | $name, (.[1:][] | select(. == "unix") | "\($name)@\(.)")
    ' "$out/release.json" |
      xargs -0 -r -n 1 -P "$NIX_BUILD_CORES" sh -c 'carapace "$1" spec >"$out/programs/$1" || exit 255' _
    cd "$out/programs"
    grep -ElZ '^ +(-[^ ,]+), \1[!&*=?]*:' -- * |
      xargs -0 -r -n 1 -P "$NIX_BUILD_CORES" sh -c 'carapace "$1" export >"$1.json" || exit 255' _
  ''
