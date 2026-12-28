import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Effect, FileSystem, Predicate, Record, Schema } from 'effect';
import { recordTasks } from '#/record-tasks';

// --- [VALUES] --------------------------------------------------------------------------

const UPGRADE_INPUTS = ['flake.nix', '.github/workflows/actions.lock', '.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const FOLLOW_LOCK = fileURLToPath(import.meta.resolve('#/follow-lock'));
const RELOCK = { apply: ['gh-actions-lock', '--no-narrow', '--no-interactive'], preview: ['gh-actions-lock', '--no-fix', '--no-narrow', '--no-interactive'] } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const sweepBuildCache = Effect.fnUntraced(function* (workspaceRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const remove = (path: string) => fs.remove(path, { recursive: true, force: true });
    const children = (path: string) =>
        fs.lstat(path).pipe(
            Effect.flatMap(({ type }) => (type === 'Directory' ? fs.readDirectory(path) : Effect.succeed(Array.empty<string>()))),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
        );
    const cache = join(workspaceRoot, '.cache');
    const base = join(cache, '.build');
    const entries = (yield* children(cache)).includes('.build') ? yield* children(base) : [];
    yield* Effect.forEach(
        entries,
        (name) => {
            const target = join(base, name);
            const sweep =
                name === 'pulumi'
                    ? Effect.flatMap(children(target), (paths) =>
                          Effect.forEach(
                              paths.filter((child) => child !== 'stacks'),
                              (child) => remove(join(target, child)),
                              { discard: true },
                          ),
                      )
                    : remove(target);
            return fs.lstat(target).pipe(
                Effect.flatMap(({ type }) => (type === 'SymbolicLink' ? Effect.void : sweep)),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
            );
        },
        { discard: true },
    );
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '{package,project}.json',
    options: Schema.Struct({}),
    nodes:
        (_, { configFiles, glob, readProjectName, targetName, upgrade, workspaceRoot }) =>
        (file: string) =>
            file === (configFiles.includes('project.json') ? 'project.json' : 'package.json')
                ? Effect.gen(function* () {
                      const [flakes = [], locks = [], ...actionGlobs] = yield* glob(UPGRADE_INPUTS);
                      const actions = actionGlobs.flat();
                      const apply = ['nx', 'run-many', '-t', targetName('upgrade'), '--exclude', readProjectName('.')] as const;
                      const hasFlake = flakes.length > 0;
                      const moves = [
                          ...Array.map(flakes, () => ({ apply: ['nix', 'flake', 'update'], preview: ['nix', 'flake', 'update', '--output-lock-file', '/dev/null'], environment: ['nix', 'develop', '--command', 'env', '-0'] }) as const),
                          ...Array.map(locks, (lock) => ({ apply: ['rm', lock] }) as const),
                          ...(actions.length > 0 ? [{ apply: ['arbitre', 'update', '--apply'], preview: ['arbitre', 'update', '--diff'] } as const] : []),
                          ...Array.map(actions.length > 0 ? flakes : [], () => ({ apply: ['node', NxWorkspace.relativize(workspaceRoot, FOLLOW_LOCK), ...actions] }) as const),
                          ...Array.map(locks, () => RELOCK),
                          ...(hasFlake ? [{ apply, preview: [...apply, '--dryRun'] } as const] : []),
                      ];
                      return {
                          listings: UPGRADE_INPUTS,
                          projects: {
                              '.': {
                                  clean: {
                                      parallelism: false,
                                      dependsOn: [{ projects: '*', target: targetName('clean'), params: 'forward' }],
                                      metadata: { description: "Under configuration cache, resets this checkout's Nx graph data and daemon and sweeps non-symlinked .cache/.build entries outside pulumi/stacks", help: { command: 'nx reset --help', example: { options: { dryRun: true } } } },
                                  },
                                  targets: Array.match(moves, {
                                      onEmpty: Array.empty,
                                      onNonEmpty: (commands) => [
                                          upgrade({
                                              technology: hasFlake ? 'nix' : 'github-actions',
                                              options: { commands },
                                              inputs: [],
                                              description: hasFlake ? 'Updates flake inputs and enters the refreshed shell, moves action references and the Actions lock, and then runs upgrade across all other projects' : 'Moves GitHub Action references and updates the Actions lock',
                                              help: hasFlake ? 'nix flake update --help' : 'arbitre update --help',
                                          }),
                                      ],
                                  }),
                              },
                          },
                      };
                  })
                : {},
    hooks: {
        postTasksExecution: Effect.fnUntraced(function* (_, context) {
            const { taskResults, workspaceRoot, targetName } = context;
            const clean = Record.values(taskResults).find(({ status, task: { projectRoot, target, overrides } }) => status === 'success' && projectRoot === '.' && target.target === targetName('clean') && (target.configuration === 'cache' || overrides['cache'] === true || overrides['cache'] === 'true'));
            const { cache, dryRun = clean?.task.overrides['dry-run'] } = clean?.task.overrides ?? {};
            const live = Effect.map(Predicate.isNullish(dryRun) ? Config.withDefault(Config.Boolean('NX_DRY_RUN'), false) : Effect.succeed(dryRun), (dry) => dry !== true && dry !== 'true');
            yield* clean === undefined || cache === false || cache === 'false'
                ? Effect.void
                : Effect.promise(() => import('@rasm/process/run')).pipe(
                      Effect.flatMap(({ runProcess }) => Effect.andThen(sweepBuildCache(workspaceRoot), runProcess([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset', '--only-workspace-data', '--only-daemon'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' }))),
                      Effect.when(live),
                  );
            yield* recordTasks(context);
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
