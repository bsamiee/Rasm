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
                        description: `Reports tool rows of ${MISE} and each environment with a lock that their lock lacks for a locked platform`,
                        help: { command: 'mise lock --help', example: { args: ['--check'] } },
                    },
                },
                'fix--mise': {
                    ...locking(),
                    inputs: [],
                    metadata: {
                        description: 'Writes the lock rows check--mise reports, moving no pinned version',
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
                        description: 'Removes tool versions no tracked config or tool stub selects and no running process started from, and under configuration cache the mise cache, downloads excluded',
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
                        description: 'Empties ARTIFACTS_DIR after every other clean target, and under configuration cache CACHE_DIR, its Nx workspace data left to nx reset after the run',
                        help: { command: 'nx reset --help', example: { options: { folders: [{ variable: 'ARTIFACTS_DIR' }] } } },
                    },
                },
                'upgrade--mise': {
                    dependsOn: [{ projects: '*', target: 'upgrade--!(mise)', params: 'forward' }],
                    options: { commands: [['mise', 'upgrade'], [...lock, '--bump'], lock].map((apply) => ({ apply, preview: [...apply, '--dry-run'] })) },
                    inputs: [],
                    metadata: {
                        description: 'Moves every mise tool and lock row to its newest release after every other upgrade target, rows this host does not install included',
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
                        description: 'Moves external actions and reusable workflows to their newest release, keeping commit pins and version comments',
                        help: { command: 'jactionlint update --help', example: { options: { dryRun: true } } },
                    },
                },
            }),
            ...(found.includes(pixiLock) && {
                'clean--pixi': {
                    configurations: { cache: { commands: [['pixi', 'clean']] } },
                    metadata: {
                        technologies: ['pixi'],
                        description: 'Under configuration cache, removes Pixi environments and the caches in .pixi',
                        help: { command: 'pixi clean --help', example: { args: ['--activation-cache'] } },
                    },
                },
                'upgrade--pixi': {
                    options: { commands: [{ apply: ['pixi', 'update'], preview: ['pixi', 'update', '--dry-run'] }] },
                    inputs: [`{workspaceRoot}/${manifest}`, `{workspaceRoot}/${pixiLock}`],
                    metadata: {
                        technologies: ['pixi'],
                        description: 'Moves Pixi packages to the newest release their requirement allows',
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
            const results = Record.values(taskResults);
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
