import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { Array, Config, Effect, Predicate, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOOKS = '.config/hk.pkl';
const UPGRADE_INPUTS = ['flake.nix', HOOKS, '.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const UPDATE_ACTIONS = String.raw`set -euo pipefail
mode=$1
shift
root=$PWD
lock=.github/workflows/actions.lock
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
[[ ! -d .github ]] || tar -cf - .github | tar -xf - -C "$stage"
tar -cf - "$@" | tar -xf - -C "$stage"
cd "$stage"
# jactionlint and gh-actions-lock find their project at the enclosing Git repository, whose index keeps the files as read
git init --quiet
git add --all
# jactionlint holds back every ref of a workflow the lock lists, so the lock leaves the tree for gh-actions-lock to write afresh
rm -f "$lock"
jactionlint update --apply
[[ ! -f $root/flake.lock ]] || jq -r '.nodes as $nodes | $nodes[.root].inputs[] | strings | $nodes[.].locked | select(.type == "github") | "(\(.owner)/\(.repo | gsub("[.]"; "[.]"))(?:/[^@\\s]+)?)@[0-9a-f]{40}\t$1@\(.rev)"' "$root/flake.lock" |
    while IFS=$'\t' read -r pattern replacement; do sd -- "$pattern" "$replacement" "$@"; done
[[ ! -f $root/$lock ]] || gh-actions-lock --no-narrow --no-interactive
case $mode in
    apply) tar -cf - --exclude=.git . | tar -xf - -C "$root" ;;
    preview) git --no-pager diff ;;
esac`;
const PIN_HOOKS = String.raw`set -euo pipefail
version=$(nix eval --raw .#hk.version)
sd "$@" -- 'download/v[^/]+/hk@[^#]+' "download/v$version/hk@$version" ${HOOKS}`;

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
                      const [flakeFiles = [], hooks = [], ...actions] = yield* glob(UPGRADE_INPUTS);
                      const flake = Array.isReadonlyArrayNonEmpty(flakeFiles);
                      const workflows = actions.flat();
                      const commands = [
                          ...(flake ? [{ apply: Array.make('nix', 'flake', 'update'), preview: Array.make('nix', 'flake', 'update', '--output-lock-file', '/dev/stdout') }] : []),
                          ...(workflows.length > 0 ? [{ apply: Array.make('bash', '-c', UPDATE_ACTIONS, 'actions', 'apply', ...workflows), preview: Array.make('bash', '-c', UPDATE_ACTIONS, 'actions', 'preview', ...workflows) }] : []),
                          ...(flake && hooks.length > 0 ? [{ apply: Array.make('bash', '-c', PIN_HOOKS, 'hooks'), preview: Array.make('bash', '-c', PIN_HOOKS, 'hooks', '--preview') }] : []),
                      ];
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
                                  targets: Array.match(commands, {
                                      onEmpty: () => [],
                                      onNonEmpty: (steps) => [
                                          upgrade({
                                              technology: flake ? 'nix' : 'github-actions',
                                              options: { commands: steps },
                                              inputs: [],
                                              description: 'Updates flake inputs, action references and the Actions lock, then pins hk to the selected release',
                                              help: flake ? 'nix flake update --help' : 'jactionlint update --help',
                                          }),
                                      ],
                                  }),
                              },
                          },
                      };
                  })
                : unregistered('.'),
    hooks: {
        postTasksExecution: Effect.fnUntraced(function* (_, { taskResults, workspaceRoot, targetName }) {
            const clean = Record.values(taskResults).find(({ status, task: { projectRoot, target } }) => status === 'success' && projectRoot === '.' && target.target === targetName('clean') && target.configuration === 'cache');
            const { cache, dryRun = clean?.task.overrides['dry-run'] } = clean?.task.overrides ?? {};
            const live = Effect.map(Predicate.isNullish(dryRun) ? Config.withDefault(Config.Boolean('NX_DRY_RUN'), false) : Effect.succeed(dryRun), (dry) => dry !== true && dry !== 'true');
            yield* clean === undefined || cache === false || cache === 'false'
                ? Effect.void
                : Effect.promise(() => import('@rasm/process/child/run')).pipe(
                      Effect.flatMap(({ run }) => run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset', '--only-cache', '--only-workspace-data', '--only-daemon'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' })),
                      Effect.when(live),
                  );
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
