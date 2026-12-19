import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { Array, Config, Effect, Predicate, Record, Schema } from 'effect';
import { recordTasks } from '#/record-tasks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UPGRADE_INPUTS = ['flake.nix', '.config/hk.pkl', '.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const UPDATE_PINS = String.raw`set -euo pipefail
mode=$1
hooks=$4
actions=("${'$'}{@:5:$2}")
files=("${'$'}{@:5:$(( $2 + $3 ))}")
shift "$(( 4 + $2 + $3 ))"
root=$PWD
lock=.github/workflows/actions.lock
runners=.github/workflows/runners.json
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
for path in flake.lock "$lock" "$runners"; do [[ ! -f $path ]] || files+=("$path"); done
tar -cf - "${'$'}{files[@]}" | tar -xf - -C "$stage"
cd "$stage"
git init --quiet
git add --all
rm -f "$lock"
[[ ! -f flake.nix ]] || (
    cd "$root"
    nix flake update "$@" --output-lock-file "$stage/flake.lock"
)
[[ ${'$'}{#actions[@]} == 0 || $# -gt 0 ]] || jactionlint update --apply
[[ ! -f flake.lock || ${'$'}{#actions[@]} == 0 ]] || jq -r '.nodes as $nodes | $nodes[.root].inputs[] | strings | $nodes[.].locked | select(.type == "github") | "(\(.owner)/\(.repo | gsub("[.]"; "[.]"))(?:/[^@\\s]+)?)@[0-9a-f]{40}\t$1@\(.rev)"' flake.lock |
    while IFS=$'\t' read -r pattern replacement; do sd -- "$pattern" "$replacement" "${'$'}{actions[@]}"; done
[[ ! -f $runners ]] || nix eval --json --inputs-from "path:$stage" platform#lib.ciPlan.runners | (cd "$root" && oxfmt --stdin-filepath "$runners") >"$runners"
[[ ! -f $root/$lock ]] || gh-actions-lock --no-narrow --no-interactive
[[ ! -f flake.lock || ! -f $hooks ]] || {
    version=$(cd "$root" && nix eval --reference-lock-file "$stage/flake.lock" --raw .#hk.version)
    sd -- 'download/v[^/]+/hk@[^#]+' "download/v$version/hk@$version" "$hooks"
}
git add -N --all
case $mode in
    apply) git diff --name-only -z | rsync -a --ignore-times --from0 --files-from=- ./ "$root/" ;;
    preview) git --no-pager diff ;;
esac`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '{package,project}.json',
    options: Schema.Struct({}),
    nodes:
        (_, { configFiles, glob, unregistered, upgrade }) =>
        (file: string) =>
            file === (configFiles.includes('project.json') ? 'project.json' : 'package.json')
                ? Effect.gen(function* () {
                      const [flakeFiles = [], hooks = [], ...actionGlobs] = yield* glob(UPGRADE_INPUTS);
                      const actions = actionGlobs.flat();
                      const stagedConfigs = [...flakeFiles, ...hooks];
                      const flake = flakeFiles.length > 0;
                      const command = (mode: 'apply' | 'preview') => Array.make('bash', '-c', UPDATE_PINS, 'pins', mode, String(actions.length), String(stagedConfigs.length), hooks[0] ?? '', ...actions, ...stagedConfigs);
                      return {
                          ...unregistered('.'),
                          listings: UPGRADE_INPUTS,
                          projects: {
                              '.': {
                                  clean: {
                                      folders: [{ variable: 'ARTIFACTS_DIR' }],
                                      cacheFolders: [{ variable: 'CACHE_DIR' }],
                                      parallelism: false,
                                      metadata: { description: 'Clears workspace outputs and artifacts. The cache configuration also clears unowned entries in CACHE_DIR and resets Nx.', help: { command: 'nx reset --help', example: { options: { dryRun: true } } } },
                                  },
                                  targets:
                                      flake || actions.length > 0
                                          ? [
                                                upgrade({
                                                    technology: flake ? 'nix' : 'github-actions',
                                                    options: { commands: [{ apply: command('apply'), preview: command('preview'), forwardAllArgs: true }] },
                                                    inputs: [],
                                                    description: 'Updates flake inputs, action references and the Actions lock, then pins hk to the selected release',
                                                    help: flake ? 'nix flake update --help' : 'jactionlint update --help',
                                                }),
                                            ]
                                          : [],
                              },
                          },
                      };
                  })
                : unregistered('.'),
    hooks: {
        postTasksExecution: Effect.fnUntraced(function* (_, context) {
            const { taskResults, workspaceRoot, targetName } = context;
            const clean = Record.values(taskResults).find(({ status, task: { projectRoot, target } }) => status === 'success' && projectRoot === '.' && target.target === targetName('clean') && target.configuration === 'cache');
            const { cache, dryRun = clean?.task.overrides['dry-run'] } = clean?.task.overrides ?? {};
            const live = Effect.map(Predicate.isNullish(dryRun) ? Config.withDefault(Config.Boolean('NX_DRY_RUN'), false) : Effect.succeed(dryRun), (dry) => dry !== true && dry !== 'true');
            yield* clean === undefined || cache === false || cache === 'false'
                ? Effect.void
                : Effect.promise(() => import('@rasm/process/child/run')).pipe(
                      Effect.flatMap(({ run }) => run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset', '--only-cache', '--only-workspace-data', '--only-daemon'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' })),
                      Effect.when(live),
                  );
            yield* recordTasks(context);
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
