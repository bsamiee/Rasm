import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { Array, Config, Effect, Predicate, Record, Schema } from 'effect';
import { recordTasks } from '#/record-tasks';

// --- [VALUES] --------------------------------------------------------------------------

const UPGRADE_INPUTS = ['flake.nix', '.config/hk.pkl', '.github/workflows/actions.lock', '.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const FOLLOW_LOCK = String.raw`set -euo pipefail
hooks=$1
shift
runners=.github/workflows/runners.json
(( $# == 0 )) || jq -r '.nodes as $nodes | $nodes[.root].inputs[] | strings | $nodes[.].locked | select(.type == "github") | "(\(.owner)/\(.repo | gsub("[.]"; "[.]"))(?:/[^@\\s]+)?)@[0-9a-f]{40}\t$1@\(.rev)"' flake.lock |
    while IFS=$'\t' read -r pattern replacement; do sd -- "$pattern" "$replacement" "$@"; done
[[ ! -f $runners ]] || nix eval --json --inputs-from . platform#lib.ciPlan.runners | oxfmt --stdin-filepath "$runners" >"$runners"
[[ ! -f $hooks ]] || {
    version=$(nix eval --raw .#hk.version)
    sd -- 'download/v[^/]+/hk@[^#]+' "download/v$version/hk@$version" "$hooks"
    pkl download-package "package://github.com/jdx/hk/releases/download/v$version/hk@$version"
}`;
const RELOCK = { apply: ['gh-actions-lock', '--no-narrow', '--no-interactive'], preview: ['gh-actions-lock', '--no-fix', '--no-narrow', '--no-interactive'] } as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '{package,project}.json',
    options: Schema.Struct({}),
    nodes:
        (_, { configFiles, glob, unregistered, upgrade }) =>
        (file: string) =>
            file === (configFiles.includes('project.json') ? 'project.json' : 'package.json')
                ? Effect.gen(function* () {
                      const [flakes = [], [hooks = ''] = [], locks = [], ...actionGlobs] = yield* glob(UPGRADE_INPUTS);
                      const actions = actionGlobs.flat();
                      const flake = flakes.length > 0;
                      const moves = [
                          ...Array.map(flakes, () => ({ apply: ['nix', 'flake', 'update'], preview: ['nix', 'flake', 'update', '--output-lock-file', '/dev/null'] }) as const),
                          ...Array.map(locks, (lock) => ({ apply: ['rm', lock] }) as const),
                          ...(actions.length > 0 ? [{ apply: ['arbitre', 'update', '--apply'], preview: ['arbitre', 'update', '--diff'] } as const] : []),
                          ...Array.map(flakes, () => ({ apply: ['bash', '-c', FOLLOW_LOCK, 'follow-lock', hooks, ...actions] }) as const),
                          ...Array.map(locks, () => RELOCK),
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
                                  targets: Array.match(moves, {
                                      onEmpty: Array.empty,
                                      onNonEmpty: (commands) => [
                                          upgrade({
                                              technology: flake ? 'nix' : 'github-actions',
                                              options: { commands },
                                              inputs: [],
                                              description: 'Updates flake inputs and action references, then moves what the flake lock decides: actions of its GitHub inputs, the runner plan and the hk release, and last the Actions lock',
                                              help: flake ? 'nix flake update --help' : 'arbitre update --help',
                                          }),
                                      ],
                                  }),
                              },
                          },
                      };
                  })
                : unregistered('.'),
    hooks: {
        preTasksExecution: (_, { id }) => Effect.asVoid(recordTasks.start(id)),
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
            yield* recordTasks.finish(context);
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
