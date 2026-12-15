import { readFileSync, realpathSync } from 'node:fs';
import { join, posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Console, Effect, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONS = ['.github/workflows/*.{yml,yaml}', '**/action.{yml,yaml}'];
const BASE_CONFORMANCE_INPUTS = [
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
] as const;
const PLUGIN_CONFORMANCE_INPUTS: Record.ReadonlyRecord<string, readonly string[]> = {
    rust: ['{workspaceRoot}/**/Cargo.toml'],
    dotnet: ['{workspaceRoot}/**/*.{csproj,props,targets}'],
    python: ['{workspaceRoot}/**/pyproject.toml', '{workspaceRoot}/**/bench_*.py'],
    cpp: ['{workspaceRoot}/**/{CMakeLists.txt,CMakePresets.json,*.cmake,vcpkg.json}'],
    swift: ['{workspaceRoot}/**/Package.swift'],
    unreal: ['{workspaceRoot}/**/*.{uproject,uplugin}'],
    vitest: ['{workspaceRoot}/**/*.bench.*'],
};
const HOOKS = '.config/hk.pkl';
const AST_GREP = 'sgconfig.yml';
const AstGrepProject = Schema.Struct({
    ruleDirs: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    utilDirs: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    testConfigs: Schema.Struct({ testDir: Schema.String, snapshotDir: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
    customLanguages: Schema.Record(Schema.String, Schema.Struct({ libraryPath: Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)]) })).pipe(Schema.optionalKey),
});
const UPDATE_ACTIONS = String.raw`set -euo pipefail
mode=$1
shift
root=$PWD
lock=.github/workflows/actions.lock
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
[[ ! -d .github ]] || tar -cf - .github | tar -xf - -C "$stage"
tar -cf - "$@" | tar -xf - -C "$stage"
cd "$stage"
# jactionlint and gh-actions-lock find their project at the enclosing Git repository, whose index keeps the files as read
git init --quiet
git add --all
# jactionlint holds back every ref of a workflow the lock lists, so the lock leaves the tree for gh-actions-lock to write afresh
rm -f "$lock"
jactionlint update --apply
[[ ! -f $root/flake.lock ]] || jq -r '.nodes as $nodes | $nodes[.root].inputs[] | strings | $nodes[.].locked | select(.type == "github") | "(\(.owner)/\(.repo | gsub("[.]"; "[.]"))(?:/[^@\\s]+)?)@[0-9a-f]{40}\t$1@\(.rev)"' "$root/flake.lock" |
    while IFS=$'\t' read -r pattern replacement; do sd -- "$pattern" "$replacement" "$@"; done
[[ ! -f $root/$lock ]] || gh-actions-lock --no-narrow --no-interactive
case $mode in
    apply) tar -cf - --exclude=.git . | tar -xf - -C "$root" ;;
    preview) git --no-pager diff ;;
esac`;
const PIN_HOOKS = String.raw`set -euo pipefail
version=$(nix eval --raw .#hk.version)
sd "$@" -- 'download/v[^/]+/hk@[^#]+' "download/v$version/hk@$version" ${HOOKS}`;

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
                      const [workflows, [flake = false, hooks = false]] = yield* Effect.all([Effect.map(glob(ACTIONS), (found) => found.flat()), Effect.map(glob(['flake.nix', HOOKS]), (found) => found.map(Array.isReadonlyArrayNonEmpty))], { concurrency: 'unbounded' });
                      const astGrep = Result.try(() => readFileSync(join(workspaceRoot, AST_GREP), 'utf-8')).pipe(Result.flatMap(Yaml.parse), Result.getSuccess, Option.flatMap(Schema.decodeUnknownOption(AstGrepProject)));
                      const rules = nxJsonConfiguration.conformance?.rules ?? [];
                      const ruleFolders = rules.flatMap(({ rule }) => {
                          const normalized = NxWorkspace.normalizeRoot(rule);
                          return NxWorkspace.isContained(normalized) ? [NxWorkspace.ancestorsOrSelf(posix.dirname(normalized)).filter((folder) => folder !== '.')] : [];
                      });
                      const rootManifest = join(workspaceRoot, 'package.json');
                      const registeredPlugins = (nxJsonConfiguration.plugins ?? []).map((entry) => (Predicate.isString(entry) ? entry : entry.plugin));
                      const pluginFolders = Array.dedupe(
                          registeredPlugins.flatMap((specifier) =>
                              (specifier.startsWith('.')
                                  ? Option.some(posix.dirname(NxWorkspace.normalizeRoot(specifier)))
                                  : Option.fromNullishOr(NxWorkspace.findManifest(specifier, rootManifest)).pipe(
                                        Option.flatMap(Option.liftThrowable((at: string) => realpathSync(at))),
                                        Option.map((manifestPath) => posix.dirname(relativize(manifestPath))),
                                    )
                              ).pipe(
                                  Option.filter((folder) => folder !== '.' && NxWorkspace.isContained(folder)),
                                  Option.flatMapNullishOr((path) =>
                                      NxWorkspace.ancestorsOrSelf(path)
                                          .filter((folder) => folder !== '.')
                                          .find(isProject),
                                  ),
                                  Option.toArray,
                              ),
                          ),
                      );
                      const conformanceProjects = Array.dedupe([...ruleFolders.flatMap((folders) => Array.fromNullishOr(folders.find(isProject))), ...pluginFolders].map((folder) => readProjectName(folder)));
                      const ecosystemInputs = registeredPlugins.flatMap((specifier) => PLUGIN_CONFORMANCE_INPUTS[specifier.replace(/^(?:@[^\/]+\/)?nx-/v, '')] ?? []);
                      const commands = [
                          ...(flake ? [{ apply: Array.make('nix', 'flake', 'update'), preview: Array.make('nix', 'flake', 'update', '--output-lock-file', '/dev/stdout') }] : []),
                          ...(workflows.length > 0 ? [{ apply: Array.make('bash', '-c', UPDATE_ACTIONS, 'actions', 'apply', ...workflows), preview: Array.make('bash', '-c', UPDATE_ACTIONS, 'actions', 'preview', ...workflows) }] : []),
                          ...(flake && hooks ? [{ apply: Array.make('bash', '-c', PIN_HOOKS, 'hooks'), preview: Array.make('bash', '-c', PIN_HOOKS, 'hooks', '--preview') }] : []),
                      ];
                      return {
                          ...unregistered('.', ['nx.json', AST_GREP, ...Array.dedupe([...ruleFolders.flat(), ...pluginFolders]).flatMap((folder) => unregistered(folder).sources ?? [])]),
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
                                      ...(rules.length > 0
                                          ? [
                                                {
                                                    verb: 'check',
                                                    tool: 'conformance',
                                                    target: {
                                                        cache: true,
                                                        command: `${exec()} nx conformance:check`,
                                                        inputs: Plugin.joinInputs([
                                                            ...BASE_CONFORMANCE_INPUTS,
                                                            ...ecosystemInputs,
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
                                      ...Option.match(astGrep, {
                                          onNone: () => [],
                                          onSome: ({ ruleDirs = [], utilDirs = [], testConfigs = [], customLanguages = {} }) => [
                                              {
                                                  verb: 'test',
                                                  tool: 'ast-grep',
                                                  target: {
                                                      cache: true,
                                                      command: 'ast-grep test',
                                                      inputs: [
                                                          NxWorkspace.fileset(AST_GREP),
                                                          ...[...ruleDirs, ...utilDirs, ...testConfigs.map(Struct.get('testDir'))].map((folder) => NxWorkspace.fileset(folder, '**', '*')),
                                                          ...Record.values(customLanguages)
                                                              .flatMap(({ libraryPath }) => (Predicate.isString(libraryPath) ? [libraryPath] : Record.values(libraryPath)))
                                                              .map((library) => ({ fileset: NxWorkspace.fileset(library), includeIgnored: true })),
                                                          { runtime: 'ast-grep --version' },
                                                      ],
                                                      metadata: { description: `Runs the rule tests ${AST_GREP} lists against each rule's valid and invalid cases and its snapshots`, help: Plugin.help('ast-grep test --help') },
                                                  },
                                              },
                                          ],
                                      }),
                                      ...Array.match(commands, {
                                          onEmpty: () => [],
                                          onNonEmpty: (steps) => [
                                              upgrade({
                                                  technology: flake ? 'nix' : 'github-actions',
                                                  options: { commands: steps },
                                                  inputs: [],
                                                  description:
                                                      'Updates every flake input to its newest revision, then in a staged copy moves external actions and reusable workflows under the repository release policy, pins the actions of GitHub flake inputs to their locked revisions, and rewrites the Actions lock before writing them back together, then pins the hk configuration packages to the hk release of the flake',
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
                ({ task: { id }, status, code }) => Console.log(`::error title=${id.replaceAll(/[\n\r%,:]/gv, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[\n\r%]/gv, encodeURIComponent)}`),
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
