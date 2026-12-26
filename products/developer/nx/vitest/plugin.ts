import { existsSync } from 'node:fs';
import { isAbsolute, join, posix } from 'node:path';
import process from 'node:process';
import { escapeGlob, normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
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
            ...Struct.Record(['reports', 'triggers', 'globs'], Schema.Array(Schema.String)),
            hasProjects: Schema.Boolean,
            projects: Schema.Array(
                Schema.Struct({ ...Struct.Record(['name', 'dir'], Schema.String), maxWorkers: Schema.Int, ...Struct.Record(['loaded', 'setup', 'outputs', 'providers'], Schema.Array(Schema.String)), benchmark: Schema.Struct({ ...FilePatterns.fields, provider: Schema.optionalKey(Schema.String) }), test: FilePatterns }),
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
        const configFolders = new Set(configFiles.map((configFile) => posix.dirname(configFile)));
        const manifests = buildPackageJsonPatterns(workspaceRoot, (manifestPath) => readJsonFile<PackageJson>(join(workspaceRoot, manifestPath))).positive;
        const packageName = (root: string) => Option.map(readJson(posix.join(root, 'package.json'), Named), Struct.get('name'));
        return (file: string) => {
            const folder = posix.dirname(file);
            const isVitestFile = posix.parse(file).name === 'vitest.config';
            return !isVitestFile && configFiles.some((other) => posix.dirname(other) === folder && posix.parse(other).name === 'vitest.config')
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
                                  const folders = suite.hasProjects ? NxWorkspace.ancestors(posix.join(home, 'package.json')) : [folder];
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
                              const kinds = Array.dedupeWith(
                                  declaredProjects.flatMap((project) => Option.toArray(packageName(project.root)).map((name) => ({ project, owner: { root: project.root, name }, kind: project.name.replaceAll(name, '') }))),
                                  (one, other) => one.kind === other.kind,
                              );
                              const listedRoots = new Set(declaredProjects.map(Struct.get('root')));
                              const elsewhere = (suite.hasProjects ? Array.dedupe((yield* glob(manifests)).flat().map((manifestPath) => posix.dirname(manifestPath))) : []).filter(
                                  (root) =>
                                      isProject(root) &&
                                      !listedRoots.has(root) &&
                                      !readProjectSettings(root).platforms.some((system) => system === process.platform) &&
                                      Option.exists(
                                          Array.findFirst(NxWorkspace.ancestors(posix.join(root, 'package.json')), (ancestor) => configFolders.has(ancestor)),
                                          (nearest) => nearest === folder,
                                      ),
                              );
                              const lent = yield* Effect.filter(
                                  elsewhere.flatMap((root) =>
                                      Option.toArray(packageName(root)).flatMap((name) =>
                                          kinds.map(({ project, owner }) => {
                                              const substitute = (text: string) => text.replaceAll(owner.root, root).replaceAll(owner.name, name);
                                              return {
                                                  ...project,
                                                  name: substitute(project.name),
                                                  root,
                                                  home: substitute(project.home),
                                                  folders: NxWorkspace.ancestors(posix.join(root, 'package.json')),
                                                  setup: project.setup.map(substitute).filter((setupFile) => existsSync(join(workspaceRoot, setupFile))),
                                                  written: project.outputs.map(substitute),
                                              };
                                          }),
                                      ),
                                  ),
                                  (candidate) => Effect.map(Effect.all([match(candidate, candidate.test), match(candidate, candidate.benchmark)], { concurrency: 'unbounded' }), (matches) => matches.some(({ files }) => files.length > 0)),
                                  { concurrency: 'unbounded' },
                              );
                              const projects = [...declaredProjects, ...lent];
                              const projectsByRoot = Array.groupBy(projects, Struct.get('root'));
                              const triggers = suite.triggers.flatMap((trigger) => Option.toArray(Option.liftPredicate(isAbsolute(trigger) ? relativize(trigger) : normalizePath(trigger), NxWorkspace.isContained)));
                              const roots = new Map(Array.difference(Record.keys(projectsByRoot), NxWorkspace.ancestors(file)).map((root) => [root, root]));
                              const preparedRoots = yield* Effect.forEach(
                                  Record.toEntries(projectsByRoot),
                                  Effect.fnUntraced(function* ([root, group]) {
                                      const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
                                      const [benches, tests] = yield* Effect.all([Effect.forEach(group, (project) => match(project, project.benchmark), { concurrency: 'unbounded' }), Effect.forEach(group, (project) => match(project, project.test), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
                                      return { root, group, setup, benches, tests, loadedConfigFiles: Array.dedupe([...[...config.evaluated.loaded, ...group.flatMap(Struct.get('loaded'))].filter((configFile) => (findProjectForPath(configFile, roots) ?? root) === root), ...setup]) };
                                  }),
                                  { concurrency: 'unbounded' },
                              );
                              const projectNodes = preparedRoots.map(({ root, group, setup, loadedConfigFiles, benches, tests }) => {
                                  const output = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, root));
                                  const { host, platforms, implicitDependencies, ...sections } = readProjectSettings(root);
                                  const dependencyWeights = NxWorkspace.dependencyNames(sections).flatMap((dependency) => Record.toEntries(options.packageWeights ?? {}).flatMap(([pattern, floor]) => (dependency === pattern || dependency.startsWith(`${pattern}/`) ? [floor] : [])));
                                  const minimumWeight = Array.isReadonlyArrayNonEmpty(dependencyWeights) ? Number.min(context.parallel, Array.max(dependencyWeights, Number.Order)) : 1;
                                  const isHostSuite = host !== undefined && host !== 'browser';
                                  const { packages, installed } = Plugin.imports({ workspaceRoot, file, files: loadedConfigFiles.filter((configFile) => existsSync(join(workspaceRoot, configFile))), specifiers: ['vitest'] });
                                  const configInput = Plugin.configInputs({ workspaceRoot, root, input: namedInput(root), loaded: loadedConfigFiles, packages, folders: [root, ...setup.map(posix.dirname)], codegen: targetName('codegen') });
                                  const sharedInputs = [...group.flatMap(({ home }) => (home !== root && NxWorkspace.isContained(home) ? NxWorkspace.filesIn(home) : [])), ...triggers.map((trigger) => posix.join('{workspaceRoot}', trigger)), ...configInput.inputs, { env: 'NODE_ENV' }];
                                  const systemInputs = (providers: readonly string[]) => (providers.length > 0 || host === 'browser' ? browserInputs : [platformInput]);
                                  const benchPatterns = benches.filter((patterns) => patterns.files.length > 0);
                                  const benchExecutor = Option.map(decodeExecutor(readDeclaredTargets(root)[targetName('bench')]), Struct.get('executor'));
                                  const benchmarkProviders = group.flatMap(({ benchmark }) => Array.fromNullishOr(benchmark.provider).flatMap((providerPath) => Option.toArray(Option.liftPredicate(relativize(providerPath), NxWorkspace.isContained))));
                                  const step = (projectNames: readonly string[], outputFolder = output) => ({ config: file, projects: projectNames, ...(outputFolder !== undefined && { attachmentsDir: posix.join(outputFolder, 'attachments') }) });
                                  const pools = Record.toEntries(Array.groupBy(group, ({ providers }): string => (providers.length > 0 ? 'browser' : 'node'))).flatMap(([pool, poolProjects]) => {
                                      const names = new Set(poolProjects.map(Struct.get('name')));
                                      const run = tests.filter((patterns) => names.has(patterns.name) && patterns.included.length > 0 && (patterns.files.length > 0 || (benchPatterns.length === 0 && Option.isNone(benchExecutor))));
                                      return run.length > 0 ? [{ pool, poolProjects, projects: Array.dedupe(run.map(Struct.get('name'))), files: new Set(run.flatMap(Struct.get('files'))) }] : [];
                                  });
                                  const buildDeps = implicitDependencies.length > 0 ? [{ projects: implicitDependencies, target: targetName('build') }] : [];
                                  const targets = [
                                      ...pools.map(({ pool, poolProjects, projects: projectNames, files }) => {
                                          const hasMixedPools = pools.length > 1;
                                          const providers = Array.dedupe(poolProjects.flatMap(Struct.get('providers')));
                                          const stepOptions = step(projectNames, hasMixedPools && output !== undefined ? posix.join(output, pool) : output);
                                          const whole = !hasMixedPools && Record.size(projectsByRoot) === 1;
                                          const outputs = Array.dedupe([...Array.fromNullishOr(stepOptions.attachmentsDir), ...[...poolProjects.flatMap(Struct.get('outputs')), ...(whole ? [...(output === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [])].map(relativize)]).filter(
                                              NxWorkspace.isContained,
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
                                  return { root, node: { metadata: { technologies: Array.dedupe(['vitest', ...group.flatMap(Struct.get('providers'))]) }, targets }, tsconfigs: configInput.tsconfigs, installed };
                              });
                              const nodes = Record.fromIterableWith(projectNodes, ({ root, node }) => [root, node]);
                              const patterns = preparedRoots.flatMap(({ benches, tests }) => [...benches, ...tests]);
                              const listings = suite.hasProjects
                                  ? [
                                        ...manifests,
                                        '**/{playwright,vite,vitest}.config.*',
                                        ...suite.globs.map(relativize).filter(NxWorkspace.isContained),
                                        ...patterns.flatMap(({ included, positive }) => (included.every((raw) => NxWorkspace.isContained(posix.normalize(normalizePath(raw)))) ? included.map((raw) => posix.join('**', normalizePath(raw))) : positive)),
                                    ]
                                  : [posix.join(escapeGlob(folder), 'playwright.config.*'), ...patterns.flatMap(Struct.get('positive'))];
                              return {
                                  projects: Option.match(projectNodes.length > 0 ? Array.findFirst(NxWorkspace.ancestors(file), isProject) : Option.none(), {
                                      onNone: () => nodes,
                                      onSome: (owner) => ({
                                          ...nodes,
                                          [owner]: {
                                              ...nodes[owner],
                                              clean: {
                                                  cacheCommands: [{ command: Array.make('vitest', '--clearCache', '--config', posix.basename(file)), cwd: folder }],
                                                  metadata: { description: `Under configuration cache, empties every Vitest cache of ${file}`, help: Plugin.help(`${commands().exec} vitest --help`, '--clearCache') },
                                              },
                                          },
                                      }),
                                  }),
                                  installed: [...config.installed, ...projectNodes.flatMap(Struct.get('installed'))],
                                  sources: [...config.sources, ...projectNodes.flatMap(Struct.get('tsconfigs')).map(escapeGlob)],
                                  listings,
                                  folders: [...NxWorkspace.ancestors(file), ...projects.flatMap(Struct.get('folders'))],
                                  environment: ['NODE_ENV', 'ARTIFACTS_DIR', ...(projects.some(({ providers }) => providers.length > 0) ? ['CI'] : [])],
                              };
                          }),
                      });
                  });
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
