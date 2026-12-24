import process, { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Effect, Predicate, Record, Schema } from 'effect';
import { getInvocationAncestorPids } from 'nx/src/tasks-runner/task-env';
import { TaskRecord } from '#/record';
import { recordTasks } from '#/record-tasks';

// --- [VALUES] --------------------------------------------------------------------------

const UPGRADE_INPUTS = ['flake.nix', '.github/workflows/actions.lock', '.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const FOLLOW_LOCK = String.raw`set -euo pipefail
jq -r '.nodes as $nodes | $nodes[.root].inputs[] | strings | $nodes[.].locked | select(.type == "github") | "(\(.owner)/\(.repo | gsub("[.]"; "[.]"))(?:/[^@\\s]+)?)@[0-9a-f]{40}\t$1@\(.rev)"' flake.lock |
    while IFS=$'\t' read -r pattern replacement; do sd -- "$pattern" "$replacement" "$@"; done`;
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
                      const [flakes = [], locks = [], ...actionGlobs] = yield* glob(UPGRADE_INPUTS);
                      const actions = actionGlobs.flat();
                      const flake = flakes.length > 0;
                      const moves = [
                          ...Array.map(flakes, () => ({ apply: ['nix', 'flake', 'update'], preview: ['nix', 'flake', 'update', '--output-lock-file', '/dev/null'], environment: ['nix', 'develop', '--command', 'env', '-0'] }) as const),
                          ...Array.map(locks, (lock) => ({ apply: ['rm', lock] }) as const),
                          ...(actions.length > 0 ? [{ apply: ['arbitre', 'update', '--apply'], preview: ['arbitre', 'update', '--diff'] } as const] : []),
                          ...Array.map(actions.length > 0 ? flakes : [], () => ({ apply: ['bash', '-c', FOLLOW_LOCK, 'follow-lock', ...actions] }) as const),
                          ...Array.map(locks, () => RELOCK),
                      ];
                      return {
                          ...unregistered('.'),
                          listings: UPGRADE_INPUTS,
                          projects: {
                              '.': {
                                  clean: { configurations: { cache: { cache: true } }, parallelism: false, metadata: { description: "Under configuration cache, resets this checkout's Nx graph data and daemon", help: { command: 'nx reset --help', example: { options: { dryRun: true } } } } },
                                  targets: Array.match(moves, {
                                      onEmpty: Array.empty,
                                      onNonEmpty: (commands) => [
                                          upgrade({
                                              technology: flake ? 'nix' : 'github-actions',
                                              options: { commands },
                                              inputs: [],
                                              description: 'Updates flake inputs and action references, then moves what the flake lock decides: actions of its GitHub inputs and the runner plan, and last the Actions lock',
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
        preTasksExecution: (_, { id }) => {
            const inherited = getInvocationAncestorPids().length > 0 || process.env[TaskRecord.request] !== undefined;
            process.env[NxWorkspace.invocation] = (inherited ? process.env[NxWorkspace.invocation] : undefined) ?? id;
        },
        postTasksExecution: Effect.fnUntraced(function* (_, context) {
            const { taskResults, workspaceRoot, targetName } = context;
            const clean = Record.values(taskResults).find(({ status, task: { projectRoot, target } }) => status === 'success' && projectRoot === '.' && target.target === targetName('clean') && target.configuration === 'cache');
            const { cache, dryRun = clean?.task.overrides['dry-run'] } = clean?.task.overrides ?? {};
            const live = Effect.map(Predicate.isNullish(dryRun) ? Config.withDefault(Config.Boolean('NX_DRY_RUN'), false) : Effect.succeed(dryRun), (dry) => dry !== true && dry !== 'true');
            yield* clean === undefined || cache === false || cache === 'false'
                ? Effect.void
                : Effect.promise(() => import('@rasm/process/child/run')).pipe(
                      Effect.flatMap(({ run }) => run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset', '--only-workspace-data', '--only-daemon'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' })),
                      Effect.when(live),
                  );
            yield* recordTasks(context);
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
