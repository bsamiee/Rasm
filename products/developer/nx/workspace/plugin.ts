import { posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Config, Console, Effect, Option, Order, Predicate, Record, Schema, String, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MISE_LAYOUTS = [
    { config: '.config/mise/config.toml', sidecars: '.config/mise/locks' },
    { config: '.config/mise.toml', sidecars: '.config/mise/locks' },
    { config: 'mise.toml', sidecars: '.mise/locks' },
] as const;
const MISERC = ['.miserc.toml', '.config/miserc.toml'] as const;
const ROOT_GLOBS = [`{${MISE_LAYOUTS.map(({ config }) => config).join(',')}}`, `{${MISE_LAYOUTS.map(({ config }) => posix.join(posix.dirname(config), 'mise.*.lock')).join(',')}}`, '{.config/hk.pkl,hk.pkl}', '{.github/workflows/*,**/action.{yml,yaml}}'];

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/{package,project}.json',
    options: Schema.Struct({}),
    nodes: Effect.fnUntraced(function* (missed, { configFiles, glob, isProject, unregistered, executor, nxExecutor, targetName, toolTarget, toolGlob, upgrade, readDeclaredTargets }) {
        const rootFile = ['package.json', 'project.json'].find((candidate) => configFiles.includes(candidate));
        const [miseFiles = [], lockFiles = [], hkFiles = [], actions = []] = Option.getOrElse(yield* Effect.when(glob(ROOT_GLOBS), Effect.succeed(rootFile !== undefined && missed.includes(rootFile))), () => []);
        const mise = UndefinedOr.map(
            MISE_LAYOUTS.find(({ config }) => miseFiles.includes(config)),
            (layout) => ({ ...layout, dir: posix.dirname(layout.config), stem: posix.basename(layout.config, '.toml') }),
        );
        const hkConfig = ['.config/hk.pkl', 'hk.pkl'].find((candidate) => hkFiles.includes(candidate));
        const environments = Array.sort(
            lockFiles
                .filter((file) => posix.dirname(file) === mise?.dir)
                .map((file) => posix.basename(file, '.lock').slice('mise.'.length))
                .filter(String.isNonEmpty),
            Order.combine(
                Order.mapInput(Order.Number, (name: string) => name.split('-').length),
                Order.String,
            ),
        );
        const envFlags = [[], ...environments.map((environment) => ['--env', environment])];
        const technologies = [...(mise === undefined ? [] : ['mise']), ...(actions.length > 0 ? ['github-actions'] : [])];
        return (file: string) => {
            const root = posix.dirname(file);
            const bridged = Record.filter(readDeclaredTargets(root), (target, name): target is TargetConfiguration => Option.isSome(toolTarget(name)) && Predicate.isObject(target) && (target['executor'] !== undefined || target['command'] !== undefined || target['inputs'] !== undefined));
            return file === rootFile
                ? {
                      projects: {
                          '.': {
                              ...(technologies.length > 0 && { metadata: { technologies } }),
                              clean: {
                                  ...(mise !== undefined && { commands: [Array.make('mise', 'prune', '--yes')], cacheCommands: [Array.make('mise', 'cache', 'clear')] }),
                                  folders: [{ variable: 'ARTIFACTS_DIR' }],
                                  cacheFolders: [{ variable: 'CACHE_DIR' }],
                                  parallelism: false,
                                  metadata: {
                                      description:
                                          mise === undefined ? 'Empties ARTIFACTS_DIR, and under configuration cache empties CACHE_DIR before resetting Nx' : 'Prunes unused mise tool versions and empties ARTIFACTS_DIR, and under configuration cache clears the mise cache and empties CACHE_DIR before resetting Nx',
                                      help: { command: mise === undefined ? 'nx reset --help' : 'mise prune --help', example: { options: { dryRun: true } } },
                                  },
                              },
                              targets: [
                                  { verb: 'clean', target: { inputs: [] } },
                                  ...Record.collect(bridged, (name, target) => ({ name, target })),
                                  ...(mise === undefined
                                      ? []
                                      : [
                                            {
                                                verb: 'check',
                                                tool: 'mise',
                                                technology: 'mise',
                                                target: {
                                                    executor: nxExecutor('run'),
                                                    options: { commands: envFlags.map((envFlag) => ['mise', ...envFlag, 'lock', '--check']) },
                                                    cache: true,
                                                    inputs: [paths.fileset(mise.dir, `${mise.stem}*.toml`), paths.fileset(mise.dir, 'mise*.lock'), paths.fileset(mise.sidecars, '**/*'), ...MISERC.map((rc) => paths.fileset(rc)), '{workspaceRoot}/rust-toolchain.toml', { runtime: 'mise --version' }],
                                                    metadata: {
                                                        description: `Reports tool rows of ${mise.config} and each locked environment that their lock lacks for a locked platform`,
                                                        help: { command: 'mise lock --help', example: { args: ['--check'] } },
                                                    },
                                                },
                                            },
                                            {
                                                verb: 'fix',
                                                merge: true,
                                                technology: 'mise',
                                                target: {
                                                    executor: nxExecutor('run'),
                                                    options: { commands: envFlags.map((envFlag) => ['mise', ...envFlag, 'lock']) },
                                                    inputs: [],
                                                    metadata: {
                                                        description: 'Writes the lock rows check--mise reports, moving no pinned version',
                                                        help: { command: 'mise lock --help', example: { args: ['--platform', 'linux-x64'] } },
                                                    },
                                                },
                                            },
                                            {
                                                verb: 'upgrade',
                                                tool: 'mise',
                                                technology: 'mise',
                                                target: {
                                                    executor: executor('upgrade'),
                                                    dependsOn: [{ projects: '*', target: toolGlob('upgrade', targetName('upgrade', 'mise')), params: 'forward' }],
                                                    options: { environments, ...(hkConfig !== undefined && { hkConfig }) },
                                                    inputs: [],
                                                    metadata: {
                                                        description: 'Moves every mise tool and locked environment to its newest release after every other upgrade target, and hk.pkl package imports to that hk',
                                                        help: { command: 'mise upgrade --help', example: { options: { dryRun: true } } },
                                                    },
                                                } satisfies TargetConfiguration,
                                            },
                                        ]),
                                  ...(actions.length > 0
                                      ? [
                                            upgrade('jactionlint', {
                                                technology: 'github-actions',
                                                options: { commands: [{ apply: ['jactionlint', 'update', '--apply'], preview: ['jactionlint', 'update', '--diff'] }] },
                                                inputs: ['{projectRoot}/.github/**/*', '{projectRoot}/**/action.{yml,yaml}'],
                                                description: 'Moves external actions and reusable workflows to their newest release, keeping commit pins and version comments',
                                                help: 'jactionlint update --help',
                                            }),
                                        ]
                                      : []),
                              ],
                          },
                      },
                      sources: [escapeGlob(file), ...ROOT_GLOBS],
                  }
                : { ...(isProject(root) && !Record.isEmptyRecord(bridged) && { projects: { [root]: { targets: bridged } } }), ...unregistered(root) };
        };
    }),
    hooks: {
        postTasksExecution: Effect.fnUntraced(function* (_, { taskResults, workspaceRoot, targetName }) {
            const results = Record.values(taskResults);
            const annotated = yield* Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false);
            yield* Effect.forEach(
                annotated ? results.filter(({ status }) => status === 'failure' || status === 'stopped') : [],
                ({ task: { id }, status, code }) => Console.log(`::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`),
                { discard: true },
            );
            yield* Effect.when(
                Effect.tryPromise({ try: () => import('@rasm/process/run'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load @rasm/process/run') }).pipe(
                    Effect.flatMap(({ run }) => run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' })),
                ),
                Effect.succeed(results.some(({ status, task: { target, projectRoot } }) => status === 'success' && projectRoot === '.' && target.target === targetName('clean') && target.configuration === 'cache')),
            );
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
