import { realpathSync } from 'node:fs';
import { join, posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Console, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONS = ['.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const CONFORMANCE_INPUTS = [
    '{workspaceRoot}/nx.json',
    '{workspaceRoot}/**/.gitignore',
    '{workspaceRoot}/.nxignore',
    '{workspaceRoot}/pnpm-workspace.yaml',
    '{workspaceRoot}/pnpm-lock.yaml',
    '{workspaceRoot}/**/package.json',
    '{workspaceRoot}/**/project.json',
    '{workspaceRoot}/**/tsconfig*.json',
    '{workspaceRoot}/**/{executors,generators}.json',
    '{workspaceRoot}/**/{executors,generators}/**/schema.json',
    '{workspaceRoot}/**/Cargo.toml',
    '{workspaceRoot}/**/*.{csproj,fsproj,vbproj,props,targets}',
    '{workspaceRoot}/**/pyproject.toml',
    '{workspaceRoot}/**/{CMakeLists.txt,CMakePresets.json,*.cmake,vcpkg.json}',
    '{workspaceRoot}/**/Package.swift',
    '{workspaceRoot}/**/*.{uproject,uplugin}',
    '{workspaceRoot}/**/*.bench.*',
    '{workspaceRoot}/**/bench_*.py',
] as const;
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
    glob: '{package,project}.json',
    options: Schema.Struct({}),
    nodes:
        (_, { configFiles, exec, glob, isProject, nxJsonConfiguration, readProjectName, relativize, unregistered, upgrade, workspaceRoot }) =>
        (file: string) =>
            file === (configFiles.includes('project.json') ? 'project.json' : 'package.json')
                ? Effect.gen(function* () {
                      const [workflows, [flake = false, hooks = false]] = yield* Effect.all([Effect.map(glob(ACTIONS), (found) => found.flat()), Effect.map(glob([FLAKE, HOOKS]), (found) => found.map(Array.isReadonlyArrayNonEmpty))], { concurrency: 'unbounded' });
                      const rules = nxJsonConfiguration.conformance?.rules ?? [];
                      const ruleFolders = rules
                          .map(({ rule }) => NxWorkspace.normalizeRoot(rule))
                          .filter(NxWorkspace.isContained)
                          .map((path) => NxWorkspace.ancestorsOrSelf(posix.dirname(path)).filter((folder) => folder !== '.'));
                      const ruleProjects = Array.dedupe(ruleFolders.flatMap((folders) => Array.fromNullishOr(folders.find(isProject)).map((folder) => readProjectName(folder))));
                      const rootManifest = join(workspaceRoot, 'package.json');
                      const pluginFolders = Array.dedupe(
                          (nxJsonConfiguration.plugins ?? [])
                              .map((entry) => (Predicate.isString(entry) ? entry : entry.plugin))
                              .flatMap((specifier) => {
                                  const resolved = specifier.startsWith('.')
                                      ? Option.some(posix.dirname(NxWorkspace.normalizeRoot(specifier)))
                                      : Option.fromNullishOr(NxWorkspace.findManifest(specifier, rootManifest)).pipe(
                                            Option.flatMap(Option.liftThrowable((at: string) => realpathSync(at))),
                                            Option.map((manifestPath) => posix.dirname(relativize(manifestPath))),
                                        );
                                  return Option.filter(resolved, (folder) => folder !== '.' && NxWorkspace.isContained(folder)).pipe(
                                      Option.flatMapNullishOr((path) =>
                                          NxWorkspace.ancestorsOrSelf(path)
                                              .filter((folder) => folder !== '.')
                                              .find(isProject),
                                      ),
                                      Option.toArray,
                                  );
                              }),
                      );
                      const pluginProjects = Array.dedupe(pluginFolders.map((folder) => readProjectName(folder)));
                      const conformanceProjects = Array.dedupe([...ruleProjects, ...pluginProjects]);
                      const steps = [
                          { held: workflows.length > 0, commands: [{ apply: Array.make('jactionlint', 'update', '--apply'), preview: Array.make('jactionlint', 'update', '--diff') }], inputs: ['.github/jactionlint.yaml', ...ACTIONS] },
                          { held: flake, commands: [{ apply: Array.make('nix', 'flake', 'update'), preview: Array.make('nix', 'flake', 'update', '--output-lock-file', '/dev/stdout') }], inputs: [FLAKE, 'flake.lock'] },
                          { held: flake && workflows.length > 0, commands: [{ apply: Array.make('bash', '-c', PIN_ACTIONS, 'pin', ...workflows) }], inputs: [] },
                          { held: flake && hooks, commands: [{ apply: Array.make('bash', '-c', PIN_HOOKS) }], inputs: [HOOKS] },
                      ].filter(Struct.get('held'));
                      return {
                          ...unregistered('.', ['nx.json', ...Array.dedupe([...ruleFolders.flat(), ...pluginFolders]).flatMap((folder) => unregistered(folder).sources ?? [])]),
                          listings: ACTIONS,
                          projects: {
                              '.': {
                                  clean: {
                                      folders: [{ variable: 'ARTIFACTS_DIR' }],
                                      cacheFolders: [{ variable: 'CACHE_DIR' }],
                                      parallelism: false,
                                      metadata: { description: 'Clears workspace outputs and artifacts. The cache configuration also clears unowned entries in CACHE_DIR and resets Nx.', help: { command: 'nx reset --help', example: { options: { dryRun: true } } } },
                                  },
                                  targets: [
                                      { verb: 'clean', target: { inputs: [] } },
                                      ...(rules.length > 0
                                          ? [
                                                {
                                                    verb: 'check',
                                                    tool: 'conformance',
                                                    target: {
                                                        cache: true,
                                                        command: `${exec()} nx conformance:check`,
                                                        inputs: NxWorkspace.joinInputs([
                                                            ...CONFORMANCE_INPUTS,
                                                            ...(Array.isReadonlyArrayNonEmpty(conformanceProjects)
                                                                ? [
                                                                      { input: 'default', projects: conformanceProjects },
                                                                      { input: 'default', projects: conformanceProjects, dependencies: true },
                                                                  ]
                                                                : []),
                                                        ]),
                                                        metadata: { description: 'Checks workspace conformance rules against the project graph', help: Plugin.help('nx conformance:check --help') },
                                                    },
                                                },
                                            ]
                                          : []),
                                      ...Array.match(steps.flatMap(Struct.get('commands')), {
                                          onEmpty: () => [],
                                          onNonEmpty: (commands) => [
                                              upgrade({
                                                  technology: flake ? 'nix' : 'github-actions',
                                                  options: { commands },
                                                  inputs: steps.flatMap(Struct.get('inputs')).map((input) => `{workspaceRoot}/${input}`),
                                                  description:
                                                      'Updates external actions and reusable workflows under the repository release policy, then every flake input to its newest revision, pinning the actions of GitHub inputs to their locked revisions and the hk configuration packages to the hk release of the flake',
                                                  help: 'nix flake update --help',
                                              }),
                                          ],
                                      }),
                                  ],
                              },
                          },
                      };
                  })
                : unregistered('.'),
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
