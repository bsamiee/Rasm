import { existsSync } from 'node:fs';
import { isAbsolute, join, posix } from 'node:path';
import process from 'node:process';
import { escapeGlob, normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, combineGlobPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Number, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeExecutor = Schema.decodeUnknownOption(Schema.Struct({ executor: Schema.String }));
const Named = Schema.Struct({ name: Schema.NonEmptyString });
const FilePatterns = Schema.Struct(Struct.Record(['include', 'exclude'], Schema.Array(Schema.String)));
const Reply = Schema.Struct({
    suite: Schema.OptionFromOptionalKey(
        Schema.Struct({
            attachmentsDir: Schema.String,
            seedFlag: Schema.NonEmptyString,
            ...Struct.Record(['cacheDirs', 'reports', 'triggers', 'globs'], Schema.Array(Schema.String)),
            hasProjects: Schema.Boolean,
            projects: Schema.Array(
                Schema.Struct({
                    ...Struct.Record(['name', 'dir'], Schema.String),
                    maxWorkers: Schema.Int,
                    ...Struct.Record(['loaded', 'setup', 'tsconfigs', 'outputs', 'providers'], Schema.Array(Schema.String)),
                    benchmark: Schema.Struct({ ...FilePatterns.fields, provider: Schema.optionalKey(Schema.String) }),
                    test: FilePatterns,
                }),
            ),
        }),
    ),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: Plugin.configFile('{vite,vitest}'),
    options: Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString), packageWeights: Schema.optionalKey(Schema.Record(Schema.String, Schema.Int.check(Schema.isGreaterThan(0)))) }),
    nodes: (_missed, context) => {
        const { workspaceRoot, configFiles, nxJsonConfiguration, options, commands, executor, targetName, isProject, namedInput, readProjectSettings, relativize, resolveOutput, glob, platformInput, browserInputs, readDeclaredTargets, readJson } = context;
        const testRootInput = 'test' in (nxJsonConfiguration.namedInputs ?? {}) ? 'test' : 'default';
        const configFolders = Map.groupBy(configFiles, posix.dirname);
        const manifests = buildPackageJsonPatterns(workspaceRoot, (manifestPath) => readJsonFile<PackageJson>(join(workspaceRoot, manifestPath))).positive;
        const packageName = (root: string) => Option.map(readJson(posix.join(root, 'package.json'), Named), Struct.get('name'));
        return (file: string) => {
            const folder = posix.dirname(file);
            const isVitestFile = posix.parse(file).name === 'vitest.config';
            return !isVitestFile && configFolders.get(folder)?.some((other) => posix.parse(other).name === 'vitest.config') === true
                ? {}
                : Effect.gen(function* () {
                      const config = yield* Plugin.config({ context, file, module: import.meta.resolve('#/resolve-config'), reply: Reply, specifiers: isVitestFile ? ['vitest'] : ['vitest', 'vite'] });
                      return yield* Option.match(config.evaluated.suite, {
                          onNone: () => Effect.succeed({ sources: config.sources, installed: config.installed, environment: ['NODE_ENV'] }),
                          onSome: Effect.fnUntraced(function* (suite) {
                              const scope = (home: string, pattern: string) => {
                                  const [ups, down] = Array.span(posix.normalize(normalizePath(pattern)).split('/'), (part) => part === '..');
                                  return isAbsolute(pattern) ? Option.liftPredicate(relativize(pattern), NxWorkspace.isContained) : Option.map(Option.liftPredicate(posix.join(home, ...ups), NxWorkspace.isContained), (base) => posix.join(escapeGlob(base), ...down));
                              };
                              const declaredProjects = yield* Effect.forEach(suite.hasProjects || isProject(folder) ? suite.projects : [], ({ dir, loaded, ...project }) => {
                                  const home = relativize(dir);
                                  const folders = suite.hasProjects ? NxWorkspace.ancestorsOrSelf(home) : [folder];
                                  return Effect.fromOption(Array.findFirst(folders, isProject), () => new Cause.UnknownError(dir, `${file} declares a project under ${home}, which no project root holds`)).pipe(
                                      Effect.map((root) => ({ ...project, root, home, folders, loaded: loaded.map(relativize), setup: project.setup.map(relativize) })),
                                  );
                              });
                              const match = Effect.fnUntraced(function* ({ name, home }: (typeof declaredProjects)[number], { include, exclude }: typeof FilePatterns.Type) {
                                  const [included, negated] = Array.partition(include, (raw) => (raw.startsWith('!') ? Result.fail(raw.slice(1)) : Result.succeed(raw)));
                                  const positive = Array.dedupe(included.flatMap((raw) => Option.toArray(scope(home, raw))));
                                  const files = yield* glob(positive, [...negated.flatMap((raw) => Option.toArray(scope(home, raw))), ...exclude.flatMap((pattern) => (pattern.startsWith('**/') ? [pattern] : Option.toArray(scope(home, pattern))))]);
                                  return { name, included, positive, files: Array.dedupe(files.flat()) };
                              });
                              const listedRoots = new Set(declaredProjects.map(Struct.get('root')));
                              const elsewhere = (suite.hasProjects ? Array.dedupe((yield* glob(manifests)).flat().map(posix.dirname)) : []).filter(
                                  (root) => !listedRoots.has(root) && isProject(root) && !readProjectSettings(root).platforms.some((system) => system === process.platform) && NxWorkspace.ancestorsOrSelf(root).find((ancestor) => configFolders.has(ancestor)) === folder,
                              );
                              const kinds = Array.dedupeWith(
                                  (elsewhere.length > 0 ? declaredProjects : []).flatMap((project) => Option.toArray(packageName(project.root)).map((name) => ({ project, owner: { root: project.root, name }, kind: project.name.replaceAll(name, '') }))),
                                  (one, other) => one.kind === other.kind,
                              );
                              const candidates = elsewhere.flatMap((root) =>
                                  Option.toArray(packageName(root)).flatMap((name) =>
                                      kinds.map(({ project, owner }) => {
                                          const substitute = (text: string) => text.replaceAll(owner.root, root).replaceAll(owner.name, name);
                                          return {
                                              ...project,
                                              name: substitute(project.name),
                                              root,
                                              home: substitute(project.home),
                                              folders: NxWorkspace.ancestorsOrSelf(root),
                                              setup: project.setup.map(substitute).filter((setupFile) => existsSync(join(workspaceRoot, setupFile))),
                                              tsconfigs: project.tsconfigs.map(substitute),
                                              outputs: project.outputs.map(substitute),
                                          };
                                      }),
                                  ),
                              );
                              const matched = yield* Effect.forEach([...declaredProjects, ...candidates], (project) => Effect.all({ bench: match(project, project.benchmark), test: match(project, project.test) }, { concurrency: 'unbounded' }).pipe(Effect.map((matches) => ({ project, ...matches }))), {
                                  concurrency: 'unbounded',
                              });
                              const selected = matched.filter(({ project, bench, test }) => listedRoots.has(project.root) || bench.files.length + test.files.length > 0);
                              const projectsByRoot = Array.groupBy(selected, ({ project }) => project.root);
                              const triggers = suite.triggers.flatMap((trigger) => Option.toArray(Option.liftPredicate(isAbsolute(trigger) ? relativize(trigger) : normalizePath(trigger), NxWorkspace.isContained)));
                              const roots = new Map(Array.difference(Record.keys(projectsByRoot), NxWorkspace.ancestors(file)).map((root) => [root, root]));
                              const byOwner = Map.groupBy(config.evaluated.loaded, (path) => findProjectForPath(path, roots));
                              const projectNodes = Record.toEntries(projectsByRoot).map(([root, projects]) => {
                                  const group = projects.map(Struct.get('project'));
                                  const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
                                  const setupImports = Plugin.imports({ workspaceRoot, files: setup.filter((path) => existsSync(join(workspaceRoot, path))), follow: true });
                                  const setupSources = Array.dedupe([...setup, ...setupImports.files.map(relativize), ...setupImports.manifests.map(relativize)]).filter(NxWorkspace.isWorkspacePath);
                                  const loaded = Array.dedupe([...(byOwner.get(undefined) ?? []), ...(byOwner.get(root) ?? []), ...group.flatMap(Struct.get('loaded')).filter(NxWorkspace.isWorkspacePath)]);
                                  const benches = projects.map(Struct.get('bench'));
                                  const tests = projects.map(Struct.get('test'));
                                  const output = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, root));
                                  const { host, platforms, implicitDependencies, ...sections } = readProjectSettings(root);
                                  const dependencyWeights = NxWorkspace.dependencyNames(sections).flatMap((dependency) => Record.toEntries(options.packageWeights ?? {}).flatMap(([pattern, floor]) => (dependency === pattern || dependency.startsWith(`${pattern}/`) ? [floor] : [])));
                                  const minimumWeight = Array.isReadonlyArrayNonEmpty(dependencyWeights) ? Number.min(context.parallel, Array.max(dependencyWeights, Number.Order)) : 1;
                                  const isHostSuite = host !== undefined && host !== 'browser';
                                  const { packages, installed } = Plugin.imports({ workspaceRoot, file, files: loaded, specifiers: ['vitest'] });
                                  const folders = [folder, root, ...group.map(Struct.get('home')), ...setupSources.map(posix.dirname)];
                                  const configInput = Plugin.configInputs({ workspaceRoot, root, input: namedInput(root), loaded: Array.union(loaded, setupSources), packages: Array.union(packages, setupImports.packages), folders, tsconfigs: group.flatMap(Struct.get('tsconfigs')), codegen: targetName('codegen') });
                                  const sharedInputs = [...group.flatMap(({ home }) => (home !== root && NxWorkspace.isContained(home) ? NxWorkspace.filesIn(home) : [])), ...triggers.map((trigger) => posix.join('{workspaceRoot}', trigger)), ...configInput.inputs, { env: 'NODE_ENV' }];
                                  const systemInputs = (providers: readonly string[]) => (providers.length > 0 || host === 'browser' ? browserInputs : [platformInput]);
                                  const benchPatterns = benches.filter((patterns) => patterns.files.length > 0);
                                  const benchExecutor = Option.map(decodeExecutor(readDeclaredTargets(root)[targetName('bench')]), Struct.get('executor'));
                                  const benchmarkProviders = group.flatMap(({ benchmark }) => Array.fromNullishOr(benchmark.provider).flatMap((providerPath) => Option.toArray(Option.liftPredicate(relativize(providerPath), NxWorkspace.isContained))));
                                  const step = (projectNames: readonly string[], outputFolder = output) => ({ config: file, projects: projectNames, ...(outputFolder !== undefined && { attachmentsDir: posix.join(outputFolder, 'attachments') }) });
                                  const pools = Record.toEntries(Array.groupBy(group, ({ providers }): string => (providers.length > 0 ? 'browser' : 'node'))).flatMap(([pool, poolProjects]) => {
                                      const names = new Set(poolProjects.map(Struct.get('name')));
                                      const run = tests.filter((patterns) => names.has(patterns.name) && patterns.included.length > 0 && (patterns.files.length > 0 || (benchPatterns.length === 0 && Option.isNone(benchExecutor))));
                                      return run.length > 0 ? [{ pool, poolProjects, projectNames: Array.dedupe(run.map(Struct.get('name'))), files: new Set(run.flatMap(Struct.get('files'))) }] : [];
                                  });
                                  const buildDeps = implicitDependencies.length > 0 ? [{ projects: implicitDependencies, target: targetName('build') }] : [];
                                  const targets = [
                                      ...pools.map(({ pool, poolProjects, projectNames, files }) => {
                                          const hasMixedPools = pools.length > 1;
                                          const providers = Array.dedupe(poolProjects.flatMap(Struct.get('providers')));
                                          const stepOptions = step(projectNames, hasMixedPools && output !== undefined ? posix.join(output, pool) : output);
                                          const whole = !hasMixedPools && Record.size(projectsByRoot) === 1;
                                          const outputs = Array.dedupe([...Array.fromNullishOr(stepOptions.attachmentsDir), ...[...poolProjects.flatMap(Struct.get('outputs')), ...(whole ? [...(output === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [])].map(relativize)]).filter(
                                              (path) => path !== '.' && NxWorkspace.isContained(path),
                                          );
                                          const excludedGlobs = [...benches.flatMap(Struct.get('positive')), ...pools.flatMap((other) => [...other.files.difference(files)]).map(escapeGlob)];
                                          return {
                                              verb: isHostSuite ? 'test-host' : 'test',
                                              platforms,
                                              merge: hasMixedPools || Plugin.hasConfig(join(workspaceRoot, root), 'playwright'),
                                              technology: 'vitest',
                                              ...(hasMixedPools && { variant: pool }),
                                              randomSeed: { flags: [suite.seedFlag] },
                                              target: {
                                                  executor: executor('test'),
                                                  weight: Number.clamp(files.size, { minimum: minimumWeight, maximum: Number.max(minimumWeight, Array.max(Array.map(poolProjects, Struct.get('maxWorkers')), Number.Order)) }),
                                                  options: stepOptions,
                                                  cache: !isHostSuite,
                                                  dependsOn: [...configInput.dependsOn, ...buildDeps],
                                                  inputs: [testRootInput, ...sharedInputs, ...systemInputs(providers), ...excludedGlobs.map((path) => NxWorkspace.exclusion(root, path))],
                                                  outputs: outputs.flatMap((outputPath) => (Array.isReadonlyArrayEmpty(Array.intersection(outputs, NxWorkspace.ancestors(outputPath))) ? [NxWorkspace.fileset(outputPath)] : [])),
                                                  metadata: { ...(isHostSuite && { description: `Runs ${host} host tests of ${root}` }), help: Plugin.help(`${commands().exec} vitest run --help`, '--reporter', 'verbose') },
                                              },
                                          };
                                      }),
                                      ...(benchPatterns.length > 0 && !Option.exists(benchExecutor, (declaredExecutor) => declaredExecutor !== executor('bench'))
                                          ? [
                                                {
                                                    platforms,
                                                    ...Plugin.bench(context, {
                                                        technology: 'vitest',
                                                        help: `${commands().exec} vitest bench --help`,
                                                        dependsOn: [...configInput.dependsOn, ...buildDeps],
                                                        inputs: [
                                                            'default',
                                                            ...sharedInputs,
                                                            ...systemInputs(group.flatMap(Struct.get('providers'))),
                                                            ...benchmarkProviders.map((providerPath) => NxWorkspace.fileset(providerPath)),
                                                            ...benchPatterns.flatMap(Struct.get('positive')).map((pattern) => posix.join('{workspaceRoot}', pattern)),
                                                        ],
                                                        options: { ...step(Array.dedupe(benchPatterns.map(Struct.get('name')))), ...(output !== undefined && { outputPath: posix.join(output, 'bench') }), ...(host !== undefined && { ecosystem: host }) },
                                                    }),
                                                },
                                            ]
                                          : []),
                                  ];
                                  return {
                                      root,
                                      node: { metadata: { technologies: Array.dedupe(['vitest', ...group.flatMap(Struct.get('providers'))]) }, targets },
                                      playwright: pools.length === 1 ? [posix.join(escapeGlob(root).replaceAll(',', String.raw`\,`), 'playwright')] : [],
                                      sources: [...configInput.tsconfigs, ...setupSources],
                                      installed: [...installed, ...setupImports.installed, ...configInput.installed],
                                      externalNodes: configInput.externalNodes,
                                  };
                              });
                              const nodes = Record.fromIterableWith(projectNodes, ({ root, node }) => [root, node]);
                              const playwright = projectNodes.flatMap(Struct.get('playwright'));
                              const patterns = matched.flatMap(({ bench, test }) => [bench, test]);
                              const listings = suite.hasProjects
                                  ? [
                                        ...manifests,
                                        '**/{vite,vitest}.config.*',
                                        ...suite.globs.map(relativize).filter(NxWorkspace.isContained),
                                        ...patterns.flatMap(({ included, positive }) => (included.every((raw) => NxWorkspace.isContained(posix.normalize(normalizePath(raw)))) ? included.map((raw) => posix.join('**', normalizePath(raw))) : positive)),
                                    ]
                                  : patterns.flatMap(Struct.get('positive'));
                              return {
                                  externalNodes: Record.fromEntries(projectNodes.flatMap(({ externalNodes }) => Record.toEntries(externalNodes))),
                                  projects: Option.match(projectNodes.length > 0 ? Array.findFirst(NxWorkspace.ancestors(file), isProject) : Option.none(), {
                                      onNone: () => nodes,
                                      onSome: (owner) => ({
                                          ...nodes,
                                          [owner]: {
                                              ...nodes[owner],
                                              clean: { cachePatterns: Array.dedupe(suite.cacheDirs.map(relativize).filter((path) => path !== '.' && NxWorkspace.isContained(path))).map(escapeGlob), metadata: { description: `Under configuration cache, empties every Vitest and Vite cache of ${file}` } },
                                          },
                                      }),
                                  }),
                                  installed: [...config.installed, ...projectNodes.flatMap(Struct.get('installed'))],
                                  sources: [...config.sources, ...projectNodes.flatMap(Struct.get('sources')).map(escapeGlob)],
                                  listings: [...listings, ...(playwright.length > 0 ? [Plugin.configFile(combineGlobPatterns(playwright), '.')] : [])],
                                  folders: [...NxWorkspace.ancestors(file), ...matched.flatMap(({ project }) => project.folders)],
                                  environment: ['NODE_ENV', 'ARTIFACTS_DIR', 'CACHE_DIR', 'VITEST_FS_MODULE_CACHE_PATH', ...(selected.some(({ project }) => project.providers.length > 0) ? ['CI'] : [])],
                              };
                          }),
                      });
                  });
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
