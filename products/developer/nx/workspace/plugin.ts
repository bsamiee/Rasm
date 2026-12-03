import { join, posix, resolve } from 'node:path';
import process from 'node:process';
import { type CreateNodesResultArray, type ProjectConfiguration, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { Config, Effect, Formatter, Option, Record, Schema } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest } from 'effect/http';
import { resetHandler } from 'nx/src/command-line/reset/reset';
import { withRunManyOptions } from 'nx/src/command-line/yargs-utils/shared-options';
import { splitArgsIntoNxArgsAndOverrides } from 'nx/src/utils/command-line-utils';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import yargs from 'yargs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERVER = 'NX_SELF_HOSTED_REMOTE_CACHE_SERVER';
const ANNOTATED = Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false);
const MISE = '.config/mise.toml';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ remoteCacheTimeout: Schema.DurationFromString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('Infinity'))) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, preTasksExecution, postTasksExecution } = infer(
    import.meta.url,
    '**/{package,project}.json',
    function* (files, workspace) {
        const { workspaceRoot, isProject } = workspace;
        const manifestAt = yield* Config.String('PIXI_WORKSPACE_MANIFEST').pipe(
            Config.orElse(() => Config.String('PIXI_PROJECT_MANIFEST')),
            Config.withDefault('{pixi,pyproject}.toml'),
        );
        const manifest = workspace.relativize(resolve(workspaceRoot, manifestAt));
        const pixiLock = posix.join(posix.dirname(manifest), 'pixi.lock');
        const [found = [], miseLocks = []] = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspaceRoot, [`{${MISE},.github/workflows/*,${pixiLock}}`, '.config/mise.*.lock']));
        const environments = miseLocks.map((file) => posix.basename(file, '.lock').slice('mise.'.length)).toSorted();
        const lock = ['mise', ...(environments.length > 0 ? ['--env', environments.join(',')] : []), 'lock'];
        const locking = (...mode: readonly string[]) => ({ executor: 'nx:run-commands', options: { commands: [[], ...environments.map((environment) => ['--env', environment])].map((env) => ['mise', ...env, 'lock', ...mode]), parallel: false } });
        const targets: Readonly<Record<string, TargetConfiguration>> = {
            ...(found.includes(MISE) && {
                'check--mise': {
                    ...locking('--check'),
                    cache: true,
                    inputs: ['{workspaceRoot}/.config/mise*.toml', '{workspaceRoot}/.config/mise*.lock', '{workspaceRoot}/.config/mise/locks/**/*', '{workspaceRoot}/rust-toolchain.toml', { runtime: 'mise --version' }],
                    metadata: {
                        description: `Reports a tool row of ${MISE} or of an environment config beside it that its lock lacks for a locked platform, with mise lock --check under no environment and under each environment holding a lock`,
                        help: { command: 'mise lock --help', example: { args: ['--check'] } },
                    },
                },
                'fix--mise': {
                    ...locking(),
                    inputs: [],
                    metadata: {
                        description: `Writes the lock rows check--mise reports missing, every locked platform of each tool row of ${MISE} and of the environment configs beside it, with mise lock under no environment and under each environment holding a lock, moving no pinned version`,
                        help: { command: 'mise lock --help', example: { args: ['--platform', 'linux-x64'] } },
                    },
                },
                'clean--mise': {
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
                'clean--nx': {
                    dependsOn: [{ projects: '*', target: 'clean--!(nx)', params: 'forward' }],
                    options: { folders: [{ variable: 'ARTIFACTS_DIR' }] },
                    inputs: [],
                    configurations: { cache: { folders: [{ variable: 'ARTIFACTS_DIR' }, { variable: 'CACHE_DIR' }] } },
                    metadata: {
                        technologies: ['nx'],
                        description: `Empties the folder ARTIFACTS_DIR of ${MISE} names once every other clean target ran, and under configuration cache the folder CACHE_DIR names too, whose entry holding Nx workspace data nx reset empties once the run's tasks end`,
                        help: { command: 'nx reset --help', example: { options: { folders: [{ variable: 'ARTIFACTS_DIR' }] } } },
                    },
                },
                'upgrade--mise': {
                    dependsOn: [{ projects: '*', target: 'upgrade--!(mise)', params: 'forward' }],
                    options: { commands: [['mise', 'upgrade'], [...lock, '--bump'], lock].map((apply) => ({ apply, preview: [...apply, '--dry-run'] })) },
                    inputs: [],
                    metadata: {
                        description: `Moves every tool row of ${MISE} to its newest release with mise upgrade, then moves every row of its lock and of each environment lock beside it with mise lock --bump, rows this host installs none of included, and locks the rows that read a version from a lock that moved with mise lock, once every other upgrade target ran`,
                        help: { command: 'mise upgrade --help', example: { options: { dryRun: true } } },
                    },
                },
            }),
            ...(found.some((file) => posix.dirname(file) === '.github/workflows') && {
                'upgrade--jactionlint': {
                    options: { commands: [{ apply: ['jactionlint', 'update', '--apply'], preview: ['jactionlint', 'update', '--diff'] }] },
                    inputs: ['{projectRoot}/.github/**/*'],
                    metadata: {
                        technologies: ['github-actions'],
                        description: 'Moves every external action and reusable workflow the workflows and composite actions of the repository use to its newest release with jactionlint update --apply, keeping commit pins and their version comments',
                        help: { command: 'jactionlint update --help', example: { options: { dryRun: true } } },
                    },
                },
            }),
            ...(found.includes(pixiLock) && {
                'clean--pixi': {
                    configurations: { cache: { commands: [['pixi', 'clean']] } },
                    metadata: {
                        technologies: ['pixi'],
                        description: 'Under configuration cache, removes the installed Pixi environments and the caches of the .pixi folder of the workspace with pixi clean',
                        help: { command: 'pixi clean --help', example: { args: ['--activation-cache'] } },
                    },
                },
                'upgrade--pixi': {
                    options: { commands: [{ apply: ['pixi', 'update'], preview: ['pixi', 'update', '--dry-run'] }] },
                    inputs: [`{workspaceRoot}/${manifest}`, `{workspaceRoot}/${pixiLock}`],
                    metadata: {
                        technologies: ['pixi'],
                        description: 'Moves every package of the Pixi environments to the newest release its requirement allows and rewrites pixi.lock with pixi update',
                        help: { command: 'pixi update --help', example: { options: { dryRun: true } } },
                    },
                },
            }),
        };
        const manifests = files.filter((file) => isProject(posix.dirname(file)));
        const overrides = yield* workspace.forEach(manifests, (file) => Effect.sync(() => readJsonFile<PackageJson & Pick<ProjectConfiguration, 'targets'>>(join(workspaceRoot, file))));
        return [
            ...overrides.map(([file, { scripts = {}, nx, targets: stated = nx?.targets ?? {} }]): CreateNodesResultArray[number] => {
                const rows = { ...stated, ...Record.map(scripts, (command, name) => ({ command, ...stated[name] })) };
                return [file, { projects: { [posix.dirname(file)]: { targets: Record.filter(rows, ({ executor, command, inputs }, name) => name.includes('--') && (executor ?? command ?? inputs) !== undefined) } } }];
            }),
            ...files.filter((file) => file === 'package.json' && found.length > 0).map((file): CreateNodesResultArray[number] => [file, { projects: { '.': { metadata: { technologies: ['mise'] }, targets } } }]),
        ];
    },
    {
        before: Effect.fnUntraced(function* (options, { id, argv, nxJsonConfiguration }) {
            const [{ remoteCacheTimeout }, server, project, token, client] = yield* Effect.all([
                Schema.decodeEffect(Options)(options ?? {}),
                Config.option(Config.String(SERVER)),
                Config.option(Config.String('NX_TASK_TARGET_PROJECT')),
                Config.option(Config.Redacted('NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN')),
                HttpClient.HttpClient,
            ]);
            const args = withRunManyOptions(yargs(argv.slice(2)))
                .help(false)
                .parseSync();
            const { nxArgs } = splitArgsIntoNxArgsAndOverrides(args, 'run-one', { printWarnings: false }, nxJsonConfiguration);
            if (Option.isNone(server) || Option.isSome(project) || nxArgs.skipNxCache === true || nxArgs.skipRemoteCache === true) {
                return;
            }
            const request = HttpClientRequest.get(`${server.value}/v1/cache/${id}`, { accept: 'application/octet-stream' });
            yield* HttpClient.filterStatus(client, (status) => status === 200 || status === 404)
                .execute(Option.match(token, { onNone: () => request, onSome: (bearer) => HttpClientRequest.bearerToken(request, bearer) }))
                .pipe(
                    Effect.timeout(remoteCacheTimeout),
                    Effect.catch((error) =>
                        Effect.flatMap(ANNOTATED, (annotated) => {
                            const warning = `Remote cache ${server.value} serves no read, so this run uses the local cache alone: ${Formatter.format(error)}`;
                            Object.assign(process.env, { [SERVER]: '' });
                            return Effect.logWarning(annotated ? `::warning title=Nx remote cache::${warning}` : warning);
                        }),
                    ),
                );
        }, Effect.provide(FetchHttpClient.layer)),
        after: Effect.fnUntraced(function* (_, { taskResults }) {
            const results = Object.values(taskResults);
            const unsuccessful = (yield* ANNOTATED) ? results.filter(({ status }) => status === 'failure' || status === 'stopped') : [];
            yield* Effect.forEach(unsuccessful, ({ task: { id }, status, code }) => Effect.log(`::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`), { discard: true });
            yield* Effect.when(
                Effect.promise(() => resetHandler({})),
                Effect.succeed(results.some(({ status, task: { target } }) => status === 'success' && target.target === 'clean--nx' && target.configuration === 'cache')),
            );
        }),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes, postTasksExecution, preTasksExecution };
