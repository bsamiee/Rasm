import { posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Console, Effect, Predicate, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONS = ['.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const FLAKE = 'flake.nix';
const HOOKS = '.config/hk.pkl';
const PIN_ACTIONS = String.raw`set -euo pipefail
jq -r '.nodes as $nodes | $nodes[.root].inputs[] | strings | $nodes[.].locked | select(.type == "github") | "(\(.owner)/\(.repo | gsub("[.]"; "[.]"))/\\S+)@[0-9a-f]{40}\t$1@\(.rev)"' flake.lock |
    while IFS=$'\t' read -r pattern replacement; do sd -- "$pattern" "$replacement" "$@"; done`;
const PIN_HOOKS = String.raw`set -euo pipefail
version=$(nix eval --raw .#hk.version)
sd -- 'download/v[^/]+/hk@[^#]+' "download/v$version/hk@$version" ${HOOKS}`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/{package,project}.json',
    options: Schema.Struct({}),
    nodes: Effect.fnUntraced(function* (missed, { configFiles, exec, glob, isProject, nxJsonConfiguration, readProjectName, unregistered, upgrade }) {
        const manifests = new Set(configFiles);
        const rootManifest = manifests.has('project.json') ? 'project.json' : 'package.json';
        const scanRoot = missed.includes(rootManifest);
        const workflows = scanRoot ? (yield* glob(ACTIONS)).flat() : [];
        const [flake = false, hooks = false] = scanRoot ? (yield* glob([FLAKE, HOOKS])).map(Array.isReadonlyArrayNonEmpty) : [];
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
            ...Array.match(
                [
                    ...(workflows.length > 0 ? [{ apply: Array.make('jactionlint', 'update', '--apply'), preview: Array.make('jactionlint', 'update', '--diff') }] : []),
                    ...(flake
                        ? [
                              { apply: Array.make('nix', 'flake', 'update'), preview: Array.make('nix', 'flake', 'update', '--output-lock-file', '/dev/stdout') },
                              ...(workflows.length > 0 ? [{ apply: Array.make('bash', '-c', PIN_ACTIONS, 'pin', ...workflows) }] : []),
                              ...(hooks ? [{ apply: Array.make('bash', '-c', PIN_HOOKS) }] : []),
                          ]
                        : []),
                ],
                {
                    onEmpty: () => [],
                    onNonEmpty: (commands) => [
                        upgrade({
                            technology: flake ? 'nix' : 'github-actions',
                            options: { commands },
                            inputs: [...(workflows.length > 0 ? ['{workspaceRoot}/.github/jactionlint.yaml', ...ACTIONS.map((pattern) => `{workspaceRoot}/${pattern}`)] : []), ...(flake ? [`{workspaceRoot}/${FLAKE}`, '{workspaceRoot}/flake.lock', ...(hooks ? [`{workspaceRoot}/${HOOKS}`] : [])] : [])],
                            description: 'Updates external actions and reusable workflows under the repository release policy, then every flake input to its newest revision, pinning the actions of GitHub inputs to their locked revisions and the hk configuration packages to the hk release of the flake',
                            help: 'nix flake update --help',
                        }),
                    ],
                },
            ),
        ];
        return (file: string) => {
            const root = posix.dirname(file);
            const project = posix.join(root, 'project.json');
            const sources = unregistered(root, root === '.' ? rootSources : []);
            return (file !== project && manifests.has(project)) || (root !== '.' && !isProject(root))
                ? sources
                : {
                      ...sources,
                      ...(root === '.' && {
                          listings: ACTIONS,
                          projects: {
                              [root]: {
                                  clean: {
                                      folders: [{ variable: 'ARTIFACTS_DIR' }],
                                      cacheFolders: [{ variable: 'CACHE_DIR' }],
                                      parallelism: false,
                                      metadata: { description: 'Clears workspace outputs and artifacts. The cache configuration also clears unowned entries in CACHE_DIR and resets Nx.', help: { command: 'nx reset --help', example: { options: { dryRun: true } } } },
                                  },
                                  targets: rootTargets,
                              },
                          },
                      }),
                  };
        };
    }),
    hooks: {
        postTasksExecution: Effect.fnUntraced(function* (_, { taskResults, workspaceRoot, targetName }) {
            const results = Record.values(taskResults);
            yield* Effect.forEach(
                results.filter(({ status }) => status === 'failure' || status === 'stopped'),
                ({ task: { id }, status, code }) => Console.log(`::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`),
                { discard: true },
            ).pipe(Effect.when(Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false)));
            const clean = results.find(({ status, task: { projectRoot, target } }) => status === 'success' && projectRoot === '.' && target.target === targetName('clean') && target.configuration === 'cache');
            const { cache, dryRun = clean?.task.overrides['dry-run'] } = clean?.task.overrides ?? {};
            const live = Effect.map(Predicate.isNullish(dryRun) ? Config.withDefault(Config.Boolean('NX_DRY_RUN'), false) : Effect.succeed(dryRun), (dry) => dry !== true && dry !== 'true');
            yield* clean === undefined || cache === false || cache === 'false'
                ? Effect.void
                : Effect.promise(() => import('@rasm/process/child/run')).pipe(
                      Effect.flatMap(({ run }) => run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' })),
                      Effect.when(live),
                  );
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
