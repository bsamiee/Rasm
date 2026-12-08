import { basename, join, posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Config, Console, Effect, Match, Option, Order, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT_GLOBS = ['{.config/mise.toml,mise.toml}', '{.config/mise.*.lock,mise.*.lock}', '{.config/hk.pkl,hk.pkl}', '.github/workflows/*', '**/action.{yml,yaml}'];

// --- [MODELS] --------------------------------------------------------------------------

const ProjectName = Schema.Struct({ name: Schema.NonEmptyString });
const PackageName = Schema.Union([Schema.Struct({ nx: ProjectName }), ProjectName]);
const ProjectTargets = Schema.Struct({ targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });
const PackageTargets = Schema.Struct({ nx: Schema.optionalKey(ProjectTargets) });

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['checkTargetName', 'checkMiseTargetName', 'fixTargetName', 'cleanTargetName', 'upgradeTargetName', 'upgradeMiseTargetName', 'upgradeJactionlintTargetName'], Schema.optionalKey(Schema.NonEmptyString)))) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const pickPrimary = (found: readonly string[], candidates: readonly string[]) => candidates.find((candidate) => found.includes(candidate));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/{package,project}.json',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, { configFiles, glob, readJson, isProject, unregistered, executor, nxExecutor, targetName }) {
        const rootFile = pickPrimary(configFiles, ['package.json', 'project.json']);
        const [miseFiles = [], lockFiles = [], hkFiles = [], workflows = [], actions = []] = Option.getOrElse(yield* Effect.when(glob(ROOT_GLOBS), Effect.succeed(rootFile !== undefined && missed.includes(rootFile))), () => []);
        const mise = UndefinedOr.map(pickPrimary(miseFiles, ['.config/mise.toml', 'mise.toml']), (config) => {
            const dir = posix.dirname(config);
            return {
                config,
                dir,
                environments: Array.sort(
                    lockFiles
                        .filter((file) => posix.dirname(file) === dir)
                        .map((file) => posix.basename(file, '.lock').slice('mise.'.length))
                        .filter(String.isNonEmpty),
                    Order.combine(
                        Order.mapInput(Order.Number, (name: string) => name.split('-').length),
                        Order.String,
                    ),
                ),
            };
        });
        const hkConfig = pickPrimary(hkFiles, ['.config/hk.pkl', 'hk.pkl']);
        const hasActions = workflows.length > 0 || actions.length > 0;
        return (file: string) => {
            const root = posix.dirname(file);
            const readBridged = () =>
                Record.filter(
                    (posix.basename(file) === 'project.json' ? Option.getOrUndefined(readJson(file, ProjectTargets))?.targets : Option.getOrUndefined(readJson(file, PackageTargets))?.nx?.targets) ?? {},
                    (target, name): target is TargetConfiguration => name.includes('--') && Predicate.isObject(target) && (target['executor'] !== undefined || target['command'] !== undefined || target['inputs'] !== undefined),
                );
            return Match.value(file).pipe(
                Match.when(
                    (at) => at !== rootFile && !isProject(root),
                    () => unregistered(root),
                ),
                Match.when(
                    (at) => at !== rootFile,
                    () => {
                        const sources = root === '.' ? Array.dedupe([escapeGlob(file), 'package.json']) : [escapeGlob(file)];
                        const bridged = readBridged();
                        return Record.isEmptyRecord(bridged) ? { sources } : { projects: { [root]: { targets: bridged } }, sources };
                    },
                ),
                Match.orElse(() => {
                    const envFlags = [[], ...(mise?.environments ?? []).map((environment) => ['--env', environment])];
                    const upgradeMiseName = targetName('upgrade', 'mise');
                    const technologies = [...(mise === undefined ? [] : ['mise']), ...(hasActions ? ['github-actions'] : [])];
                    return {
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
                                    ...Record.collect(readBridged(), (name, target) => ({ name, target })),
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
                                                      inputs: [
                                                          ...['mise*.toml', 'miserc.toml', 'mise*.lock'].map((name) => posix.join('{workspaceRoot}', mise.dir, name)),
                                                          ...(mise.dir === '.config' ? ['{workspaceRoot}/.config/mise/locks/**/*'] : []),
                                                          '{workspaceRoot}/rust-toolchain.toml',
                                                          { runtime: 'mise --version' },
                                                      ],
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
                                                      dependsOn: [{ projects: '*', target: upgradeMiseName.startsWith('upgrade--') ? `upgrade--!(${escapeGlob(upgradeMiseName.slice('upgrade--'.length))})` : 'upgrade--*', params: 'forward' }],
                                                      options: {
                                                          environments: mise.environments,
                                                          miseLock: posix.join(mise.dir, 'mise.lock'),
                                                          ...(hkConfig !== undefined && { hkConfig }),
                                                      },
                                                      inputs: [],
                                                      metadata: {
                                                          description: 'Moves every mise tool and locked environment to its newest release after every other upgrade target and keeps hk.pkl synced',
                                                          help: { command: 'mise upgrade --help', example: { options: { dryRun: true } } },
                                                      },
                                                  } satisfies TargetConfiguration,
                                              },
                                          ]),
                                    ...(hasActions
                                        ? [
                                              {
                                                  verb: 'upgrade',
                                                  tool: 'jactionlint',
                                                  technology: 'github-actions',
                                                  target: {
                                                      executor: nxExecutor('upgrade'),
                                                      options: { commands: [{ apply: ['jactionlint', 'update', '--apply'], preview: ['jactionlint', 'update', '--diff'] }] },
                                                      inputs: ['{projectRoot}/.github/**/*', '{projectRoot}/**/action.{yml,yaml}'],
                                                      metadata: {
                                                          description: 'Moves external actions and reusable workflows to their newest release, keeping commit pins and version comments',
                                                          help: { command: 'jactionlint update --help', example: { options: { dryRun: true } } },
                                                      },
                                                  },
                                              },
                                          ]
                                        : []),
                                ],
                            },
                        },
                        sources: [escapeGlob(file), ...ROOT_GLOBS],
                    };
                }),
            );
        };
    }),
    hooks: {
        postTasksExecution: Effect.fnUntraced(function* (options, { taskResults, workspaceRoot }) {
            const results = Record.values(taskResults);
            const annotated = yield* Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false);
            yield* Effect.forEach(
                annotated ? results.filter(({ status }) => status === 'failure' || status === 'stopped') : [],
                ({ task: { id }, status, code }) => Console.log(`::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`),
                { discard: true },
            );
            const cleaned = new Set(results.filter(({ status, task: { target } }) => status === 'success' && target.target === (options.cleanTargetName ?? 'clean') && target.configuration === 'cache').map(({ task: { target } }) => target.project));
            yield* Effect.when(
                Effect.tryPromise({ try: () => import('@rasm/process/run'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load @rasm/process/run') }).pipe(
                    Effect.flatMap(({ run }) => run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' })),
                ),
                Effect.sync(
                    () =>
                        cleaned.size > 0 &&
                        !cleaned.isDisjointFrom(
                            new Set(
                                Option.liftThrowable(readJsonFile)(join(workspaceRoot, 'project.json')).pipe(
                                    Option.flatMap(Schema.decodeUnknownOption(ProjectName)),
                                    Option.orElse(() =>
                                        Option.liftThrowable(readJsonFile)(join(workspaceRoot, 'package.json')).pipe(
                                            Option.flatMap(Schema.decodeUnknownOption(PackageName)),
                                            Option.map((decoded) => ('nx' in decoded ? decoded.nx : decoded)),
                                        ),
                                    ),
                                    Option.match({ onNone: () => [basename(workspaceRoot), '.'], onSome: ({ name }) => [name] }),
                                ),
                            ),
                        ),
                ),
            );
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
