import { join, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { type CreateNodes, normalizePath, type PostTasksExecution, type PreTasksExecution } from '@nx/devkit';
import { emitPluginWorkerLog } from '@nx/devkit/internal';
import { globbed, within } from '@rasm/nx/files';
import { aggregated, aggregates, anchored, EXECUTORS, inferring, joined, type Verbs } from '@rasm/nx/inference';
import { line, run } from '@rasm/nx/runtime';
import { Array, Config, Duration, Effect, FileSystem, Formatter, Function, Option, Record, Schema, String } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest } from 'effect/http';
import { resetHandler } from 'nx/src/command-line/reset/reset';
import { withRunManyOptions } from 'nx/src/command-line/yargs-utils/shared-options';
import { createNodes as packageNodes } from 'nx/src/plugins/package-json';
import { ProjectJsonProjectsPlugin } from 'nx/src/plugins/project-json/build-nodes/project-json';
import { splitArgsIntoNxArgsAndOverrides } from 'nx/src/utils/command-line-utils';
import yargs from 'yargs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERVER = 'NX_SELF_HOSTED_REMOTE_CACHE_SERVER';
const ANNOTATED = Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false);
const MISE = '.config/mise.toml';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ remoteCacheTimeout: Schema.optionalKey(Schema.DurationFromString) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferVerbs = (environments: readonly string[], manifests: Array.NonEmptyReadonlyArray<string>): Readonly<Record<string, Verbs>> => {
    const lock = posix.join(posix.dirname(Array.headNonEmpty(manifests)), 'pixi.lock');
    const lockAll = ['mise', ...(Array.isReadonlyArrayNonEmpty(environments) ? ['--env', environments.join(',')] : []), 'lock'];
    const lockEach = (...mode: readonly string[]) => ({ commands: [[], ...environments.map((environment) => ['--env', environment])].map((env) => line(['mise', ...env, 'lock', ...mode])), parallel: false });
    return {
        [MISE]: {
            check: {
                mise: {
                    executor: 'nx:run-commands',
                    options: lockEach('--check'),
                    cache: true,
                    inputs: [...['mise*.toml', 'mise*.lock', 'mise/locks/**/*'].map((files) => posix.join('{workspaceRoot}', posix.dirname(MISE), files)), '{workspaceRoot}/rust-toolchain.toml', { runtime: 'mise --version' }, { externalDependencies: [] }],
                    metadata: {
                        description: `Reports a tool row of ${MISE} or of an environment config beside it that its lock lacks for a locked platform, with mise lock --check under no environment and under each environment holding a lock`,
                        help: { command: 'mise lock --help', example: { args: ['--check'] } },
                    },
                },
            },
            fix: {
                mise: {
                    executor: 'nx:run-commands',
                    options: lockEach(),
                    inputs: [{ externalDependencies: [] }],
                    metadata: {
                        description: `Writes the lock rows check--mise reports missing, every locked platform of each tool row of ${MISE} and of the environment configs beside it, with mise lock under no environment and under each environment holding a lock, moving no pinned version`,
                        help: { command: 'mise lock --help', example: { args: ['--platform', 'linux-x64'] } },
                    },
                },
            },
            clean: {
                mise: {
                    options: { commands: [['mise', 'prune', '--yes']] },
                    configurations: {
                        cache: {
                            commands: [
                                ['mise', 'prune', '--yes'],
                                ['mise', 'cache', 'clear'],
                            ],
                        },
                    },
                    metadata: {
                        description:
                            'Deletes the installed tool versions no config file or tool stub mise tracks selects and no running process was started from, and forgets tracked config files that no longer exist, with mise prune --yes, and under configuration cache then deletes the cache folder of mise, its version lists, release metadata, cached environment, and task artifacts, with mise cache clear, which keeps the downloads its download cache holds',
                        help: { command: 'mise prune --help', example: { args: ['--dry-run'] } },
                    },
                },
                nx: {
                    dependsOn: [{ projects: '*', target: 'clean--!(nx)', params: 'forward' }],
                    options: { folders: [{ variable: 'ARTIFACTS_DIR' }] },
                    configurations: { cache: { folders: [{ variable: 'ARTIFACTS_DIR' }, { variable: 'CACHE_DIR' }] } },
                    metadata: {
                        technologies: ['nx'],
                        description: `Empties the folder ARTIFACTS_DIR of ${MISE} names once every other clean target ran, and under configuration cache the folder CACHE_DIR names too, whose entry holding Nx workspace data nx reset empties once the run's tasks end`,
                        help: { command: 'nx reset --help', example: { options: { folders: [{ variable: 'ARTIFACTS_DIR' }] } } },
                    },
                },
            },
            upgrade: {
                mise: {
                    executor: EXECUTORS.upgrade,
                    dependsOn: [{ projects: '*', target: 'upgrade--!(mise)', params: 'forward' }],
                    options: { commands: [['mise', 'upgrade'], [...lockAll, '--bump'], lockAll].map((apply) => ({ apply, preview: [...apply, '--dry-run'] })) },
                    inputs: [{ externalDependencies: [] }],
                    metadata: {
                        description: `Moves every tool row of ${MISE} to its newest release with mise upgrade, then moves every row of its lock and of each environment lock beside it with mise lock --bump, rows this host installs none of included, and locks the rows that read a version from a lock that moved with mise lock, once every other upgrade target ran`,
                        help: { command: 'mise upgrade --help', example: { options: { dryRun: true } } },
                    },
                },
            },
        },
        '.github/workflows': {
            upgrade: {
                jactionlint: {
                    executor: EXECUTORS.upgrade,
                    options: { commands: [{ apply: ['jactionlint', 'update', '--apply'], preview: ['jactionlint', 'update', '--diff'] }] },
                    inputs: ['{projectRoot}/.github/**/*', { externalDependencies: [] }],
                    metadata: {
                        technologies: ['github-actions'],
                        description: 'Moves every external action and reusable workflow the workflows and composite actions of the repository use to its newest release with jactionlint update --apply, keeping commit pins and their version comments',
                        help: { command: 'jactionlint update --help', example: { options: { dryRun: true } } },
                    },
                },
            },
        },
        [lock]: {
            clean: {
                pixi: {
                    configurations: { cache: { commands: [['pixi', 'clean']] } },
                    metadata: {
                        technologies: ['pixi'],
                        description: 'Under configuration cache, removes the installed Pixi environments and the caches of the .pixi folder of the workspace with pixi clean',
                        help: { command: 'pixi clean --help', example: { args: ['--activation-cache'] } },
                    },
                },
            },
            upgrade: {
                pixi: {
                    executor: EXECUTORS.upgrade,
                    options: { commands: [{ apply: ['pixi', 'update'], preview: ['pixi', 'update', '--dry-run'] }] },
                    inputs: [...[...manifests, lock].map((file) => posix.join('{workspaceRoot}', file)), { externalDependencies: [] }],
                    metadata: {
                        technologies: ['pixi'],
                        description: 'Moves every package of the Pixi environments to the newest release its requirement allows and rewrites pixi.lock with pixi update',
                        help: { command: 'pixi update --help', example: { options: { dryRun: true } } },
                    },
                },
            },
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    '**/{package,project}.json',
    inferring(Options, run, function* (files, settings, context) {
        const { workspaceRoot } = context;
        const [fs, manifest, locks] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.String('PIXI_WORKSPACE_MANIFEST').pipe(Config.orElse(() => Config.String('PIXI_PROJECT_MANIFEST')))), globbed(workspaceRoot, [posix.join(posix.dirname(MISE), 'mise.*.lock')])]);
        const manifests = Option.match(manifest, { onNone: () => Array.make('pixi.toml', 'pyproject.toml'), onSome: (at) => Array.of(normalizePath(relative(workspaceRoot, resolve(workspaceRoot, at)))) });
        const environments = locks.map((file) => posix.basename(file, '.lock').slice('mise.'.length)).toSorted();
        const verbs = Record.filter(inferVerbs(environments, manifests), (_, at) => within(at));
        const held = yield* Effect.filter(Record.toEntries(verbs), ([at]) => fs.exists(join(workspaceRoot, at)));
        const targets = aggregated(held.map(([, tools]) => tools).reduce<Verbs>(joined, {}), 'mise', anchored(workspaceRoot));
        const projects = files.filter((file) => posix.basename(file) === 'project.json');
        const overrides = yield* Effect.promise(() => Promise.all([packageNodes[1](files, settings, context), ProjectJsonProjectsPlugin.createNodes?.[1](projects, settings, context) ?? []]));
        return [
            ...overrides.flat().map(([file, { projects: rows = {} }]) => [file, { projects: Record.map(rows, (project) => ({ targets: aggregates(project.targets ?? {}) })) }] as const),
            ...files.filter((file) => file === 'package.json' && Array.isReadonlyArrayNonEmpty(held)).map((file) => [file, { projects: { '.': { targets } } }] as const),
        ];
    }),
];

const preTasksExecution: PreTasksExecution = (options, { id, argv, nxJsonConfiguration }) =>
    run(
        Effect.gen(function* () {
            const [{ remoteCacheTimeout = Duration.infinity }, server, nested, token, annotated, client] = yield* Effect.all([
                Schema.decodeEffect(Options)(options ?? {}),
                Config.option(Config.String(SERVER)),
                Config.option(Config.String('NX_TASK_TARGET_PROJECT')),
                Config.option(Config.Redacted('NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN')),
                ANNOTATED,
                HttpClient.HttpClient,
            ]);
            const { nxArgs } = splitArgsIntoNxArgsAndOverrides(
                withRunManyOptions(yargs(argv.slice(2)))
                    .help(false)
                    .parseSync(),
                'run-one',
                { printWarnings: false },
                nxJsonConfiguration,
            );
            const reader = client.pipe(
                HttpClient.mapRequest(Option.match(token, { onNone: () => Function.identity<HttpClientRequest.HttpClientRequest>, onSome: (held) => HttpClientRequest.bearerToken(held) })),
                HttpClient.filterStatus((status) => status === 200 || status === 404),
                HttpClient.transformResponse(Effect.timeout(remoteCacheTimeout)),
            );
            const url = yield* Effect.fromOption(Option.filter(server, (held) => String.isNonEmpty(held) && Option.isNone(nested) && nxArgs.skipNxCache !== true && nxArgs.skipRemoteCache !== true));
            yield* Effect.catch(reader.get(`${url}/v1/cache/${id}`, { accept: 'application/octet-stream' }), (error) =>
                Effect.sync(() => {
                    const text = `Remote cache ${url} serves no read, so this run uses the local cache alone: ${Formatter.format(error)}`;
                    Object.assign(process.env, { [SERVER]: '' });
                    emitPluginWorkerLog('warn', annotated ? `::warning title=Nx remote cache::${text}` : text);
                }),
            );
        }).pipe(Effect.catchNoSuchElement, Effect.asVoid, Effect.provide(FetchHttpClient.layer)),
    );

const postTasksExecution: PostTasksExecution = (_, context) =>
    run(
        Effect.all(
            [
                Effect.forEach(
                    Object.values(context.taskResults).filter(({ status }) => status === 'failure' || status === 'stopped'),
                    ({ task: { id }, status, code }) => Effect.sync(() => emitPluginWorkerLog('log', `::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`)),
                    { discard: true },
                ).pipe(Effect.when(ANNOTATED)),
                Effect.promise(() => resetHandler({})).pipe(Effect.when(Effect.succeed(Object.values(context.taskResults).some(({ status, task }) => status === 'success' && task.target.target === 'clean--nx' && task.target.configuration === 'cache')))),
            ],
            { discard: true },
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes, postTasksExecution, preTasksExecution };
