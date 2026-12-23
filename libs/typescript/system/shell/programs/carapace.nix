{
  carapace,
  jq,
  lib,
  linkFarm,
  runCommand,
  specs,
  writeText,
}:
runCommand "carapace-exports-${carapace.version}.json"
  {
    nativeBuildInputs = [
      carapace
      jq
    ];
    env = {
      CARAPACE_BRIDGES = "";
      XDG_CONFIG_HOME = linkFarm "carapace-config" (
        lib.listToAttrs (
          map (
            spec:
            lib.nameValuePair "carapace/specs/${spec.name}.yaml" (
              writeText "${spec.name}.yaml" (builtins.toJSON spec)
            )
          ) specs
        )
      );
    };
  }
  ''
    export HOME=$PWD/home
    mkdir home programs
    carapace --list >completers.json
    jq -r 'to_entries[] | select(any(.value[]; .group != "bridge")) | .key' completers.json |
      xargs -P "$NIX_BUILD_CORES" -I {} sh -c 'carapace "$1" export >"programs/$1"' _ {}
    jq -n --arg version "$(carapace --version)" --slurpfile completers completers.json '
      { release: { $version, completers: $completers[0] }, programs: (reduce inputs as $program ({}; .[input_filename | ltrimstr("programs/")] = $program)) }
    ' programs/* >"$out"
  ''
