import { posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Console, Effect, Option, Predicate, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONS = ['.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const FLAKE = 'flake.nix';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/{package,project}.json',
    options: Schema.Struct({}),
    nodes: Effect.fnUntraced(function* (missed, { configFiles, exec, glob, isProject, nxJsonConfiguration, readDeclaredTargets, readProjectName, toolTarget, unregistered, upgrade }) {
        const manifests = new Set(configFiles);
        const rootManifest = manifests.has('project.json') ? 'project.json' : 'package.json';
        const scanRoot = missed.includes(rootManifest);
        const actions = scanRoot && (yield* glob(ACTIONS)).some(Array.isReadonlyArrayNonEmpty);
        const flake = scanRoot && (yield* glob([FLAKE])).some(Array.isReadonlyArrayNonEmpty);
        const rules = scanRoot ? (nxJsonConfiguration.conformance?.rules ?? []) : [];
        const ruleFolders = rules
            .map(({ rule }) => NxWorkspace.normalizeRoot(rule))
            .filter(NxWorkspace.isContained)
            .map((path) => NxWorkspace.ancestorsOrSelf(posix.dirname(path)).filter((folder) => folder !== '.'));
        const ruleProjects = Array.dedupe(ruleFolders.flatMap((folders) => Array.fromNullishOr(folders.find(isProject)).map((folder) => readProjectName(folder))));
        const rootSources = ['nx.json', ...Array.dedupe(ruleFolders.flat()).flatMap((folder) => unregistered(folder).sources ?? [])];
        const rootTargets = [
            { verb: 'clean', target: { inputs: [] } },
            ...(rules.length > 0
                ? [
                      {
                          verb: 'check',
                          tool: 'conformance',
                          target: {
                              command: `${exec()} nx conformance:check`,
                              inputs: ['{workspaceRoot}/nx.json', '{workspaceRoot}/**/{package,project,tsconfig*,executors,generators}.json', '{workspaceRoot}/**/{executors,generators}/**/schema.json', '{workspaceRoot}/**/.gitignore', ...ruleProjects.map((owner) => ({ input: 'default', projects: [owner] }))],
                              metadata: { description: 'Checks workspace conformance rules against the project graph', help: { command: 'nx conformance:check --help', example: {} } },
                          },
                      },
                  ]
                : []),
            ...(actions
                ? [
                      upgrade('jactionlint', {
                          technology: 'github-actions',
                          options: { commands: [{ apply: ['jactionlint', 'update', '--apply'], preview: ['jactionlint', 'update', '--diff'] }] },
                          inputs: ['{workspaceRoot}/.github/jactionlint.yaml', ...ACTIONS.map((pattern) => `{workspaceRoot}/${pattern}`)],
                          description: 'Updates external actions and reusable workflows under the repository release policy',
                          help: 'jactionlint update --help',
                      }),
                  ]
                : []),
            ...(flake
                ? [
                      upgrade('nix', {
                          technology: 'nix',
                          options: { commands: [{ apply: ['nix', 'flake', 'update'], preview: ['nix', 'flake', 'update', '--output-lock-file', '/dev/stdout'] }] },
                          inputs: [`{workspaceRoot}/${FLAKE}`, '{workspaceRoot}/flake.lock'],
                          description: 'Updates every flake input, the Forge platform included, to its newest revision',
                          help: 'nix flake update --help',
                      }),
                  ]
                : []),
        ];
        return (file: string) => {
            const root = posix.dirname(file);
            const project = posix.join(root, 'project.json');
            const sources = unregistered(root, root === '.' ? rootSources : []);
            if ((file !== project && manifests.has(project)) || (root !== '.' && !isProject(root))) {
                return sources;
            }

            const bridged = Record.filter(readDeclaredTargets(root), (target, name): target is TargetConfiguration => Option.isSome(toolTarget(name)) && Predicate.isObject(target) && (target['executor'] !== undefined || target['command'] !== undefined || target['inputs'] !== undefined));
            return {
                ...sources,
                ...(root === '.' && { listings: ACTIONS }),
                ...((root === '.' || !Record.isEmptyRecord(bridged)) && {
                    projects: {
                        [root]: {
                            ...(root === '.' && {
                                clean: {
                                    folders: [{ variable: 'ARTIFACTS_DIR' }],
                                    cacheFolders: [{ variable: 'CACHE_DIR' }],
                                    parallelism: false,
                                    metadata: { description: 'Clears workspace outputs and artifacts. The cache configuration also clears unowned entries in CACHE_DIR and resets Nx.', help: { command: 'nx reset --help', example: { options: { dryRun: true } } } },
                                },
                            }),
                            targets: [...(root === '.' ? rootTargets : []), ...Record.collect(bridged, (name, target) => ({ name, target }))],
                        },
                    },
                }),
            };
        };
    }),
    hooks: {
        postTasksExecution: Effect.fnUntraced(function* (_, { taskResults, workspaceRoot, targetName }) {
            const results = Record.values(taskResults);
            if (yield* Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false)) {
                yield* Effect.forEach(
                    results.filter(({ status }) => status === 'failure' || status === 'stopped'),
                    ({ task: { id }, status, code }) => Console.log(`::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`),
                    { discard: true },
                );
            }
            const clean = results.find(({ status, task: { projectRoot, target } }) => status === 'success' && projectRoot === '.' && target.target === targetName('clean') && target.configuration === 'cache');
            if (clean === undefined) {
                return;
            }
            const { cache, dryRun = clean.task.overrides['dry-run'] } = clean.task.overrides;
            if (cache === false || cache === 'false' || (dryRun ?? (yield* Config.withDefault(Config.Boolean('NX_DRY_RUN'), false))) === true || dryRun === 'true') {
                return;
            }

            const { run } = yield* Effect.promise(() => import('@rasm/process/child/run'));
            yield* run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' });
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
