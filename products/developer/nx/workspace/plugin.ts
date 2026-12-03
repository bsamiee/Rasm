import { join, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs } from 'node:util';
import { type CreateNodes, normalizePath, type PostTasksExecution, type PreTasksExecution, type TaskResult } from '@nx/devkit';
import { emitPluginWorkerLog, globWithWorkspaceContext } from '@nx/devkit/internal';
import { reset } from '@rasm/nx/executors/clean';
import { aggregated, type Anchor, anchored, EXECUTORS, inferring, inside, joined, line, manifested, type Verbs } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Config, Duration, Effect, FileSystem, Formatter, Function, Option, pipe, Record, Schema, String } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest } from 'effect/http';
import { splitArgsIntoNxArgsAndOverrides } from 'nx/src/utils/command-line-utils';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERVER = 'NX_SELF_HOSTED_REMOTE_CACHE_SERVER';
const CACHE_FLAGS = {
    skipNxCache: ['skip-nx-cache', 'skipNxCache', 'disable-nx-cache', 'disableNxCache'],
    skipRemoteCache: ['skip-remote-cache', 'skipRemoteCache', 'disable-remote-cache', 'disableRemoteCache'],
};
const ANNOTATED = Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false);
const FAILED: ReadonlySet<TaskResult['status']> = new Set(['failure', 'stopped']);
const PACKAGE = 'package.json';
const MISE = '.config/mise.toml';
const LOCK = 'pixi.lock';
const ACTIONS: Verbs = {
    upgrade: {
        jactionlint: {
            executor: EXECUTORS.upgrade,
            options: { cwd: '.', commands: [{ apply: ['jactionlint', 'update', '--apply'], preview: ['jactionlint', 'update', '--diff'] }] },
            inputs: ['{projectRoot}/.github/**/*', { externalDependencies: [] }],
            metadata: {
                technologies: ['github-actions'],
                description: 'Moves every external action and reusable workflow the workflows and composite actions of the repository use to its newest release with jactionlint update --apply, keeping commit pins and their version comments',
                help: { command: 'jactionlint update --help', example: { options: { dryRun: true } } },
            },
        },
    },
};

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ remoteCacheTimeout: Schema.optionalKey(Schema.DurationFromString) }).annotate({
    description:
        'remoteCacheTimeout: longest wait, as a number and a unit (5 seconds), for the answer to the one read each nx run no task started sends the remote cache server before its tasks, where neither --skip-nx-cache, --skip-remote-cache, nor their NX_SKIP_* and NX_DISABLE_* variables keep the run off that cache, a read answered other than 200 or 404, refused, or unanswered that long printing one warning and emptying NX_SELF_HOSTED_REMOTE_CACHE_SERVER for that run, absent waits without bound',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const ROOT = (environments: readonly string[]): readonly [string, Verbs] => {
    const scoped = Array.isReadonlyArrayNonEmpty(environments) ? ['--env', environments.join(',')] : [];
    const lock = ['mise', ...scoped, 'lock'];
    const locking = (...mode: readonly string[]) => [[], ...environments.map((environment) => ['--env', environment])].map((env) => line(['mise', ...env, 'lock', ...mode]));
    const { dir } = posix.parse(MISE);
    return [
        MISE,
        {
            check: {
                mise: {
                    executor: 'nx:run-commands',
                    options: { cwd: '.', commands: locking('--check'), parallel: false },
                    cache: true,
                    inputs: [...['mise*.toml', 'mise*.lock', 'mise/locks/**/*'].map((files) => posix.join('{workspaceRoot}', dir, files)), '{workspaceRoot}/rust-toolchain.toml', { runtime: 'mise --version' }, { externalDependencies: [] }],
                    metadata: {
                        technologies: ['mise'],
                        description: `Reports a tool row of ${MISE} or of an environment config beside it that its lock lacks for a locked platform, with mise lock --check under no environment and under each environment holding a lock`,
                        help: { command: 'mise lock --help', example: { args: ['--check'] } },
                    },
                },
            },
            fix: {
                mise: {
                    executor: 'nx:run-commands',
                    options: { cwd: '.', commands: locking(), parallel: false },
                    inputs: [{ externalDependencies: [] }],
                    metadata: {
                        technologies: ['mise'],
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
                    options: {
                        cwd: '.',
                        commands: [['mise', 'upgrade'], [...lock, '--bump'], lock].map((apply) => ({ apply, preview: [...apply, '--dry-run'] })),
                    },
                    inputs: [{ externalDependencies: [] }],
                    metadata: {
                        description: `Moves every tool row of ${MISE} to its newest release with mise upgrade, then moves every row of its lock and of each environment lock beside it with mise lock --bump, rows this host installs none of included, and locks the rows that read a version from a lock that moved with mise lock, once every other upgrade target ran`,
                        help: { command: 'mise upgrade --help', example: { options: { dryRun: true } } },
                    },
                },
            },
        },
    ];
};

const PIXI = (manifests: Array.NonEmptyReadonlyArray<string>): readonly [string, Verbs] => {
    const lock = posix.join(posix.dirname(Array.headNonEmpty(manifests)), LOCK);
    return [
        lock,
        {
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
                    options: { cwd: '.', commands: [{ apply: ['pixi', 'update'], preview: ['pixi', 'update', '--dry-run'] }] },
                    inputs: [...[...manifests, lock].map((file) => posix.join('{workspaceRoot}', file)), { externalDependencies: [] }],
                    metadata: {
                        technologies: ['pixi'],
                        description: 'Moves every package of the Pixi environments to the newest release its requirement allows and rewrites pixi.lock with pixi update',
                        help: { command: 'pixi update --help', example: { options: { dryRun: true } } },
                    },
                },
            },
        },
    ];
};

const workspace = Effect.fnUntraced(function* (files: readonly string[], anchor: Anchor) {
    const { dir, name } = posix.parse(MISE);
    const [fs, manifest, locks] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.String('PIXI_WORKSPACE_MANIFEST').pipe(Config.orElse(() => Config.String('PIXI_PROJECT_MANIFEST')))), Effect.promise(() => globWithWorkspaceContext(anchor.workspaceRoot, [posix.join(dir, `${name}.*.lock`)]))]);
    const pixi = pipe(
        manifest,
        Option.match({ onNone: () => Array.map(['pixi.toml', 'pyproject.toml'] as const, (file) => join(anchor.workspaceRoot, file)), onSome: (at) => Array.of(resolve(anchor.workspaceRoot, at)) }),
        Option.liftPredicate(Array.every(inside(anchor.workspaceRoot))),
        Option.map(Array.map((at) => normalizePath(relative(anchor.workspaceRoot, at)))),
    );
    const environments = Array.sort(
        locks.map((file) => posix.basename(file, '.lock').slice(name.length + 1)),
        String.Order,
    );
    const held = yield* Effect.filter([ROOT(environments), ['.github/workflows', ACTIONS], ...Option.toArray(Option.map(pixi, PIXI))] as const, ([at]) => fs.exists(join(anchor.workspaceRoot, at)));
    const verbs = held.reduce<Verbs>((all, [, more]) => joined(all, more), {});
    return yield* Effect.forEach(Record.isEmptyRecord(verbs) ? [] : files.filter((file) => file === PACKAGE), (file) => Effect.map(manifested(anchor.workspaceRoot, '.'), (stated) => [file, { projects: { '.': { root: '.', targets: aggregated(verbs, stated, 'mise', anchor) } } }] as const));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    PACKAGE,
    inferring(Options, run, function* (files, _settings, context) {
        return yield* workspace(files, anchored(context.workspaceRoot));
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
            const args = argv.slice(2);
            const { tokens } = parseArgs({ args, strict: false, allowPositionals: true, allowNegative: true, tokens: true, options: Record.fromIterableWith(Object.values(CACHE_FLAGS).flat(), (flag) => [flag, { type: 'boolean' }] as const) });
            const parsed = Record.map(CACHE_FLAGS, (aliases) => {
                const flag = tokens.findLast((argument) => argument.kind === 'option' && aliases.includes(argument.name));
                return flag?.kind === 'option' && !flag.rawName.startsWith('--no-') && (flag.value === undefined ? args[flag.index + 1] !== 'false' : flag.value === 'true');
            });
            const { nxArgs } = splitArgsIntoNxArgsAndOverrides(parsed, 'run-one', { printWarnings: false }, nxJsonConfiguration);
            const reader = client.pipe(
                HttpClient.mapRequest(Option.match(token, { onNone: () => Function.identity<HttpClientRequest.HttpClientRequest>, onSome: (held) => HttpClientRequest.bearerToken(held) })),
                HttpClient.filterStatus((status) => status === 200 || status === 404),
                HttpClient.transformResponse(Effect.timeout(remoteCacheTimeout)),
            );
            const reached = Option.toArray(server).filter((url) => String.isNonEmpty(url) && Option.isNone(nested) && nxArgs.skipNxCache !== true && nxArgs.skipRemoteCache !== true);
            const [, refused] = yield* Effect.partition(reached, (url) => Effect.mapError(reader.get(`${url}/v1/cache/${id}`, { accept: 'application/octet-stream' }), (error) => `Remote cache ${url} serves no read, so this run uses the local cache alone: ${Formatter.format(error)}`));
            yield* Effect.forEach(refused, (text) => Effect.all([Effect.sync(() => Object.assign(process.env, { [SERVER]: '' })), Effect.sync(() => emitPluginWorkerLog('warn', annotated ? `::warning title=Nx remote cache::${text}` : text))]), { discard: true });
        }).pipe(Effect.provide(FetchHttpClient.layer)),
    );

const postTasksExecution: PostTasksExecution = (_, context) =>
    run(
        Effect.all(
            [
                Effect.forEach(
                    Object.values(context.taskResults).filter(({ status }) => FAILED.has(status)),
                    ({ task: { id }, status, code }) => Effect.sync(() => emitPluginWorkerLog('log', `::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`)),
                    { discard: true },
                ).pipe(Effect.when(ANNOTATED)),
                reset(context),
            ],
            { discard: true },
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes, postTasksExecution, preTasksExecution };
