import { existsSync } from 'node:fs';
import { isAbsolute, join, posix } from 'node:path';
import { escapeGlob, normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Number, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BROWSER_PACKAGES = /^(?:@playwright\/|@vitest\/browser|playwright(?:-core)?$)/v;

// --- [TYPES] ---------------------------------------------------------------------------

const ProjectSettings = Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ host: Schema.optionalKey(Schema.NonEmptyString), platforms: Schema.Array(NxWorkspace.Platform).pipe(Schema.optionalKey) })), implicitDependencies: Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const PackageSettings = Schema.Struct({ nx: ProjectSettings });
const Limits = Schema.Struct({ ...NxWorkspace.dependencyFields, os: Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const decodeExecutor = Schema.decodeUnknownOption(Schema.Struct({ executor: Schema.String }));
const FilePatterns = Schema.Struct(Struct.Record(['include', 'exclude'], Schema.Array(Schema.String)));
const Reply = Schema.Struct({
    suite: Schema.OptionFromOptionalKey(
        Schema.Struct({
            attachmentsDir: Schema.String,
            seedFlag: Schema.NonEmptyString,
            ...Struct.Record(['reports', 'triggers'], Schema.Array(Schema.String)),
            listed: Schema.Boolean,
            projects: Schema.Array(
                Schema.Struct({
                    ...Struct.Record(['project', 'base'], Schema.String),
                    maxWorkers: Schema.Int,
                    ...Struct.Record(['loaded', 'setup', 'written', 'providers'], Schema.Array(Schema.String)),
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
    glob: '**/{vite,vitest}.config.{js,mjs,ts,cjs,mts,cts}',
    options: Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString) }),
    nodes: (_missed, context) => {
        const { workspaceRoot, configFiles, pluginName, nxJsonConfiguration, options, exec, executor, targetName, isProject, input, readJson, relativize, resolveOutput, glob, platformInput, readDeclaredTargets } = context;
        const codegen = targetName('codegen');
        const testRootInput = 'test' in (nxJsonConfiguration.namedInputs ?? {}) ? 'test' : 'default';
        return (file: string) => {
            const folder = posix.dirname(file);
            const isVitestFile = posix.parse(file).name === 'vitest.config';
            const siblingVitest = posix.join(escapeGlob(folder), 'vitest.config.{js,mjs,ts,cjs,mts,cts}');
            return !isVitestFile && configFiles.some((other) => posix.dirname(other) === folder && posix.parse(other).name === 'vitest.config')
                ? { sources: [escapeGlob(file)], listings: [siblingVitest] }
                : Effect.gen(function* () {
                      const config = yield* Plugin.config({ context, file, worker: import.meta.resolve('#/worker'), reply: Reply, task: { pluginName }, specifiers: isVitestFile ? ['vitest'] : ['vitest', 'vite'] });
                      const siblingListings = isVitestFile ? [] : [siblingVitest];
                      return yield* Option.match(config.evaluated.suite, {
                          onNone: () => Effect.succeed({ sources: config.sources, listings: siblingListings, installed: config.installed, environment: ['NODE_ENV'] }),
                          onSome: Effect.fnUntraced(function* (suite) {
                              const scope = (home: string, pattern: string) => {
                                  const [ups, down] = Array.span(posix.normalize(normalizePath(pattern)).split('/'), (part) => part === '..');
                                  return isAbsolute(pattern) ? Option.liftPredicate(relativize(pattern), NxWorkspace.isContained) : Option.map(Option.liftPredicate(posix.join(home, ...ups), NxWorkspace.isContained), (base) => posix.join(escapeGlob(base), ...down));
                              };
                              const projects = yield* Effect.forEach(suite.listed || isProject(folder) ? suite.projects : [], ({ base, loaded, ...project }) => {
                                  const home = relativize(base);
                                  const folders = suite.listed ? NxWorkspace.ancestors(posix.join(home, 'package.json')) : [folder];
                                  return Effect.fromOption(Array.findFirst(folders, isProject), () => new Cause.UnknownError(base, `${file} declares a project under ${home}, which no project root holds`)).pipe(
                                      Effect.map((root) => ({ ...project, root, home, loaded: loaded.map(relativize), folders, setup: project.setup.map(relativize) })),
                                  );
                              });
                              const grouped = Array.groupBy(projects, Struct.get('root'));
                              const triggers = suite.triggers.flatMap((trigger) => Option.toArray(Option.liftPredicate(isAbsolute(trigger) ? relativize(trigger) : normalizePath(trigger), NxWorkspace.isContained)));
                              const roots = new Map(Array.difference(Record.keys(grouped), NxWorkspace.ancestors(file)).map((root) => [root, root]));
                              const match = Effect.fnUntraced(function* ({ project, home }: (typeof projects)[number], { include, exclude }: typeof FilePatterns.Type) {
                                  const [kept, negated] = Array.partition(include, (raw) => (raw.startsWith('!') ? Result.fail(raw.slice(1)) : Result.succeed(raw)));
                                  const positive = Array.dedupe(kept.flatMap((raw) => Option.toArray(scope(home, raw))));
                                  const files = yield* glob(positive, [...negated.flatMap((raw) => Option.toArray(scope(home, raw))), ...exclude.flatMap((pattern) => (pattern.startsWith('**/') ? [pattern] : Option.toArray(scope(home, pattern))))]);
                                  return { project, kept, positive, files: Array.dedupe(files.flat()) };
                              });
                              const prepared = yield* Effect.forEach(
                                  Record.toEntries(grouped),
                                  Effect.fnUntraced(function* ([root, group]) {
                                      const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
                                      const [benches, tests] = yield* Effect.all([Effect.forEach(group, (held) => match(held, held.benchmark), { concurrency: 'unbounded' }), Effect.forEach(group, (held) => match(held, held.test), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
                                      return { root, group, setup, benches, tests, loadedConfigFiles: Array.dedupe([...[...config.evaluated.loaded, ...group.flatMap(Struct.get('loaded'))].filter((at) => (findProjectForPath(at, roots) ?? root) === root), ...setup]) };
                                  }),
                                  { concurrency: 'unbounded' },
                              );
                              const sharedJsonCache = new Map();
                              const evaluatedSuites = prepared.map(({ root, group, setup, loadedConfigFiles, benches, tests }) => {
                                  const output = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, root));
                                  const { metadata: { host, platforms: declaredPlatforms } = {}, implicitDependencies = [] } = Option.orElse(readJson(posix.join(root, 'project.json'), ProjectSettings), () => readJson(posix.join(root, 'package.json'), PackageSettings).pipe(Option.map(Struct.get('nx')))).pipe(
                                      Option.getOrElse((): typeof ProjectSettings.Type => ({})),
                                  );
                                  const manifest = readJson(posix.join(root, 'package.json'), Limits);
                                  const platforms = Array.intersection(NxWorkspace.platforms(Option.getOrUndefined(manifest)?.os ?? []), declaredPlatforms ?? NxWorkspace.Platform.literals);
                                  const browserPackages = Option.toArray(host === 'browser' ? manifest : Option.none()).flatMap((held) => NxWorkspace.dependencyNames(held, ['dependencies', 'devDependencies', 'optionalDependencies']).filter((name) => BROWSER_PACKAGES.test(name)));
                                  const { packages, installed } = Plugin.imports({ workspaceRoot, files: [Option.isSome(manifest) ? posix.join(root, 'package.json') : file, ...loadedConfigFiles.filter((at) => existsSync(join(workspaceRoot, at)))], specifiers: ['vitest', ...browserPackages] });
                                  const configInput = Plugin.configInputs({ workspaceRoot, root, input: input(root), loaded: loadedConfigFiles, packages, folders: [root, ...setup.map(posix.dirname)], codegen, jsonCache: sharedJsonCache });
                                  const sharedInputs = Array.dedupe([
                                      ...Array.dedupe(group.flatMap(({ home }) => (home !== root && NxWorkspace.isContained(home) ? [home] : []))).flatMap((home) => [NxWorkspace.fileset(home, '**/*'), `!${NxWorkspace.fileset(home, '**/*.md')}`]),
                                      ...triggers.map((trigger) => posix.join('{workspaceRoot}', trigger)),
                                      ...configInput.inputs,
                                      { env: 'NODE_ENV' },
                                  ]);
                                  const runtimeInput = (providers: readonly string[]) => ((providers.length > 0 || host === 'browser') && 'browser' in (nxJsonConfiguration.namedInputs ?? {}) ? 'browser' : platformInput);
                                  const benched = benches.filter((patterns) => patterns.files.length > 0);
                                  const builtProjects = implicitDependencies.filter((name) => !name.startsWith('!'));
                                  const benchExecutor = Option.map(decodeExecutor(readDeclaredTargets(root)[targetName('bench')]), Struct.get('executor'));
                                  const benchmarkProviders = Array.dedupe(group.flatMap(({ benchmark }) => Array.fromNullishOr(benchmark.provider).flatMap((at) => Option.toArray(Option.liftPredicate(relativize(at), NxWorkspace.isContained)))));
                                  const step = (selected: readonly string[], at = output) => ({ config: file, projects: selected, ...(at !== undefined && { attachmentsDir: posix.join(at, 'attachments') }) });
                                  const pools = Record.toEntries(Array.groupBy(group, ({ providers }): string => (providers.length > 0 ? 'browser' : 'node'))).flatMap(([pool, held]) => {
                                      const names = new Set(held.map(Struct.get('project')));
                                      const run = tests.filter((patterns) => names.has(patterns.project) && patterns.kept.length > 0 && (patterns.files.length > 0 || (benched.length === 0 && Option.isNone(benchExecutor))));
                                      return run.length > 0 ? [{ pool, held, projects: Array.dedupe(run.map(Struct.get('project'))), files: new Set(run.flatMap(Struct.get('files'))) }] : [];
                                  });
                                  const buildDeps = builtProjects.length > 0 ? [{ projects: builtProjects, target: targetName('build') }] : [];
                                  const targets = [
                                      ...pools.map(({ pool, held, projects: selected, files }) => {
                                          const mixed = pools.length > 1;
                                          const providers = Array.dedupe(held.flatMap(Struct.get('providers')));
                                          const stated = step(selected, mixed && output !== undefined ? posix.join(output, pool) : output);
                                          const whole = !mixed && Record.size(grouped) === 1;
                                          const written = Array.dedupe([...Array.fromNullishOr(stated.attachmentsDir), ...[...held.flatMap(Struct.get('written')), ...(whole ? [...(output === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [])].map(relativize)]).filter(NxWorkspace.isContained);
                                          const excluded = [...benches.flatMap(Struct.get('positive')), ...pools.flatMap((other) => [...other.files.difference(files)]).map(escapeGlob)];
                                          return {
                                              verb: 'test',
                                              platforms,
                                              merge: mixed || Plugin.hasConfig(join(workspaceRoot, root), 'playwright'),
                                              technology: 'vitest',
                                              ...(mixed && { variant: pool }),
                                              sampling: { flags: [suite.seedFlag] },
                                              target: {
                                                  executor: executor(providers.length > 0 ? 'browser' : 'test'),
                                                  weight: Number.clamp(files.size, { minimum: 1, maximum: Array.max(Array.map(held, Struct.get('maxWorkers')), Number.Order) }),
                                                  options: stated,
                                                  cache: true,
                                                  dependsOn: [...configInput.dependsOn, ...buildDeps],
                                                  inputs: Array.dedupe([
                                                      testRootInput,
                                                      ...sharedInputs,
                                                      runtimeInput(providers),
                                                      ...excluded.map((at) => {
                                                          const rel = posix.relative(root, at);
                                                          return `!${NxWorkspace.isContained(rel) ? posix.join('{projectRoot}', rel) : posix.join('{workspaceRoot}', at)}`;
                                                      }),
                                                  ]),
                                                  outputs: written.flatMap((at) => (Array.isReadonlyArrayEmpty(Array.intersection(written, NxWorkspace.ancestors(at))) ? [NxWorkspace.fileset(at)] : [])),
                                                  metadata: { help: Plugin.help(`${exec()} vitest run --help`, '--reporter', 'verbose') },
                                              },
                                          };
                                      }),
                                      ...(benched.length > 0 && !Option.exists(benchExecutor, (named) => named !== executor('bench'))
                                          ? [
                                                {
                                                    platforms,
                                                    ...Plugin.bench(context, {
                                                        technology: 'vitest',
                                                        help: `${exec()} vitest bench --help`,
                                                        dependsOn: [...configInput.dependsOn, ...buildDeps],
                                                        inputs: Array.dedupe(['default', ...sharedInputs, runtimeInput(group.flatMap(Struct.get('providers'))), ...benchmarkProviders.map((at) => NxWorkspace.fileset(at)), ...benched.flatMap(Struct.get('positive')).map((at) => posix.join('{workspaceRoot}', at))]),
                                                        options: { ...step(Array.dedupe(benched.map(Struct.get('project')))), ...(output !== undefined && { outputDir: posix.join(output, 'bench') }), ...(host !== undefined && { ecosystem: host }) },
                                                    }),
                                                },
                                            ]
                                          : []),
                                  ];
                                  return { root, node: { metadata: { technologies: Array.dedupe(['vitest', ...group.flatMap(Struct.get('providers'))]) }, targets }, tsconfigs: configInput.tsconfigs, installed };
                              });
                              const nodes = Record.fromIterableWith(evaluatedSuites, ({ root, node }) => [root, node]);
                              const patterns = prepared.flatMap(({ benches, tests }) => [...benches, ...tests]);
                              const patternListings = suite.listed
                                  ? [
                                        ...buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive,
                                        '**/vitest.config.{js,mjs,ts,cjs,mts,cts}',
                                        ...patterns.flatMap(({ kept, positive }) => (kept.every((raw) => NxWorkspace.isContained(posix.normalize(normalizePath(raw)))) ? kept.map((raw) => posix.join('**', normalizePath(raw))) : positive)),
                                    ]
                                  : patterns.flatMap(Struct.get('positive'));
                              return {
                                  projects: Option.match(evaluatedSuites.length > 0 ? Array.findFirst(NxWorkspace.ancestors(file), isProject) : Option.none(), {
                                      onNone: () => nodes,
                                      onSome: (owner) => ({
                                          ...nodes,
                                          [owner]: {
                                              ...nodes[owner],
                                              clean: {
                                                  cacheCommands: [{ command: Array.make('vitest', '--clearCache', '--config', posix.basename(file)), cwd: folder }],
                                                  metadata: { description: `Under configuration cache, empties every Vitest cache of ${file}`, help: Plugin.help(`${exec()} vitest --help`, '--clearCache') },
                                              },
                                          },
                                      }),
                                  }),
                                  installed: Array.dedupe([...config.installed, ...evaluatedSuites.flatMap(Struct.get('installed'))]),
                                  sources: Array.dedupe([...config.sources, ...evaluatedSuites.flatMap(Struct.get('tsconfigs')).map(escapeGlob), ...NxWorkspace.MANIFESTS]),
                                  listings: Array.dedupe([
                                      ...siblingListings,
                                      ...patternListings,
                                      ...prepared.map(({ root }) => posix.join(escapeGlob(root), 'playwright.config.{js,mjs,ts,cjs,mts,cts}')),
                                      ...[...NxWorkspace.ancestors(file), ...projects.flatMap(({ folders, root }) => folders.filter((at) => at !== root))].flatMap((at) => ['package.json', 'project.json'].map((name) => escapeGlob(posix.join(at, name)))),
                                  ]),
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
