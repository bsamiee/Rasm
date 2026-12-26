{
  carapace,
  jq,
  runCommand,
}:
runCommand "carapace-exports-${carapace.version}.json"
  {
    nativeBuildInputs = [
      carapace
      jq
    ];
    env.CARAPACE_BRIDGES = "";
  }
  ''
    export HOME=$PWD/home
    mkdir home programs
    carapace --list >completers.json
    jq --raw-output0 '
      to_entries[] | .key as $name | [.value[].group | select(. != "bridge")] | select(length > 0)
      | $name, (.[1:][] | select(. == "unix") | "\($name)@\(.)")
    ' completers.json |
      xargs -0 -r -n 1 -P "$NIX_BUILD_CORES" sh -c 'carapace "$1" export >"programs/$1" || exit 255' _
    jq -n --arg version "$(carapace --version)" --slurpfile completers completers.json '
      { release: { $version, completers: $completers[0] }, programs: (reduce inputs as $program ({}; .[input_filename | ltrimstr("programs/")] = $program)) }
    ' programs/* >"$out"
  ''
