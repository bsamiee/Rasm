import { existsSync } from 'node:fs';
import { isAbsolute, join, posix } from 'node:path';
import { escapeGlob, normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { Launch } from '@rasm/nx/launch';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Cause, Effect, HashMap, Number, Option, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BROWSER_PACKAGES = /^(?:@playwright\/|@vitest\/browser|playwright(?:-core)?$)/v;
const HOST_BOUND_CHANNELS: ReadonlySet<typeof Launch.Channel.Type> = new Set(['display', 'gpu', 'profile']);

// --- [TYPES] ---------------------------------------------------------------------------

const ProjectSettings = Schema.Struct({
    metadata: Schema.optionalKey(Schema.Struct({ host: Schema.optionalKey(Schema.NonEmptyString), platforms: Schema.Array(NxWorkspace.Platform).pipe(Schema.optionalKey), channels: Schema.Array(Launch.Channel).pipe(Schema.optionalKey) })),
    implicitDependencies: Schema.String.pipe(Schema.Array, Schema.optionalKey),
});
const PackageSettings = Schema.Struct({ nx: ProjectSettings });
const Limits = Schema.Struct({ ...WorkspaceDependencies.fields, os: Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const decodeTarget = Schema.decodeUnknownOption(Schema.Struct({ executor: Schema.optionalKey(Schema.String), options: Schema.optionalKey(Schema.Struct({ channels: Schema.Array(Launch.Channel).pipe(Schema.optionalKey) })) }));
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
                    headless: Schema.Boolean,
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
                              const toPatterns = (project: string, home: string, filePatterns: typeof FilePatterns.Type) => {
                                  const [kept, negated] = Array.partition(filePatterns.include, (raw) => (raw.startsWith('!') ? Result.fail(raw.slice(1)) : Result.succeed(raw)));
                                  return {
                                      project,
                                      home,
                                      rawPatterns: Array.dedupe(kept),
                                      positive: Array.dedupe(kept.flatMap((raw) => Option.toArray(scope(home, raw)))),
                                      exclude: Array.dedupe([...negated.flatMap((raw) => Option.toArray(scope(home, raw))), ...filePatterns.exclude.flatMap((pattern) => (pattern.startsWith('**/') ? [pattern] : Option.toArray(scope(home, pattern))))]),
                                  };
                              };
                              const prepared = Record.collect(grouped, (root, group) => {
                                  const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
                                  return {
                                      root,
                                      group,
                                      setup,
                                      loadedConfigFiles: Array.dedupe([...[...config.evaluated.loaded, ...group.flatMap(Struct.get('loaded'))].filter((at) => (findProjectForPath(at, roots) ?? root) === root), ...setup]),
                                      benches: Array.dedupe(group.map(({ project, home, benchmark }) => toPatterns(project, home, benchmark))),
                                      tests: Array.dedupe(group.map(({ project, home, test }) => toPatterns(project, home, test))),
                                  };
                              });
                              const allPatterns = prepared.flatMap(({ benches, tests }) => [...benches, ...tests]);
                              const byExclude = Array.reduce(allPatterns, HashMap.empty<readonly string[], readonly string[]>(), (held, { exclude, positive }) => HashMap.modifyAt(held, exclude, (prior) => prior.pipe(Option.getOrElse(Array.empty<string>), Array.appendAll(positive), Array.dedupe, Option.some)));
                              const matched = HashMap.fromIterable(
                                  yield* Effect.forEach(
                                      HashMap.toEntries(byExclude).filter(([, positives]) => Array.isReadonlyArrayNonEmpty(positives)),
                                      Effect.fnUntraced(function* ([exclude, positives]) {
                                          return [exclude, new Map(Array.zip(positives, yield* glob(positives, exclude)))] as const;
                                      }),
                                      { concurrency: 'unbounded' },
                                  ),
                              );
                              const sharedJsonCache = new Map();
                              const filesOf = ({ positive, exclude }: ReturnType<typeof toPatterns>) =>
                                  HashMap.get(matched, exclude).pipe(
                                      Option.map((found) => Array.dedupe(positive.flatMap((pattern) => found.get(pattern) ?? []))),
                                      Option.getOrElse(Array.empty<string>),
                                  );
                              const evaluatedSuites = prepared.map(({ root, group, setup, loadedConfigFiles, benches, tests }) => {
                                  const output = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, root));
                                  const { metadata: { host, platforms: declaredPlatforms, channels = [] } = {}, implicitDependencies = [] } = Option.orElse(readJson(posix.join(root, 'project.json'), ProjectSettings), () =>
                                      readJson(posix.join(root, 'package.json'), PackageSettings).pipe(Option.map(Struct.get('nx'))),
                                  ).pipe(Option.getOrElse((): typeof ProjectSettings.Type => ({})));
                                  const manifest = readJson(posix.join(root, 'package.json'), Limits);
                                  const manifestPlatforms = NxWorkspace.platforms(Option.getOrUndefined(manifest)?.os ?? []);
                                  const platforms = declaredPlatforms === undefined ? manifestPlatforms : manifestPlatforms.filter((system) => declaredPlatforms.includes(system));
                                  const browserDeps = Option.match(host === 'browser' ? manifest : Option.none(), {
                                      onNone: () => ({ packages: Array.empty<string>(), installed: Array.empty<string>() }),
                                      onSome: (held) => Plugin.imports({ workspaceRoot, file: posix.join(root, 'package.json'), specifiers: WorkspaceDependencies.names(held, ['dependencies', 'devDependencies', 'optionalDependencies']).filter((name) => BROWSER_PACKAGES.test(name)) }),
                                  });
                                  const configInput = Plugin.configInputs({
                                      workspaceRoot,
                                      root,
                                      input: input(root),
                                      loaded: loadedConfigFiles,
                                      packages: Array.dedupe([...Plugin.imports({ workspaceRoot, file, files: loadedConfigFiles.filter((at) => existsSync(join(workspaceRoot, at))), specifiers: ['vitest'] }).packages, ...browserDeps.packages]),
                                      folders: [root, ...setup.map(posix.dirname)],
                                      codegen,
                                      jsonCache: sharedJsonCache,
                                  });
                                  const sharedInputs = Array.dedupe([
                                      ...Array.dedupe(group.flatMap(({ home }) => (home !== root && NxWorkspace.isContained(home) ? [home] : []))).flatMap((home) => [NxWorkspace.fileset(home, '**/*'), `!${NxWorkspace.fileset(home, '**/*.md')}`]),
                                      ...triggers.map((trigger) => posix.join('{workspaceRoot}', trigger)),
                                      ...configInput.inputs,
                                      { env: 'NODE_ENV' },
                                  ]);
                                  const runtimeInput = (providers: readonly string[]) => ((providers.length > 0 || host === 'browser') && 'browser' in (nxJsonConfiguration.namedInputs ?? {}) ? 'browser' : platformInput);
                                  const benched = benches.filter((patterns) => filesOf(patterns).length > 0);
                                  const builtProjects = implicitDependencies.filter((name) => !name.startsWith('!'));
                                  const declaredTargets = readDeclaredTargets(root);
                                  const benchExecutor = decodeTarget(declaredTargets[targetName('bench')]).pipe(Option.flatMapNullishOr(Struct.get('executor')));
                                  const benchmarkProviders = Array.dedupe(group.flatMap(({ benchmark }) => Array.fromNullishOr(benchmark.provider).flatMap((at) => Option.toArray(Option.liftPredicate(relativize(at), NxWorkspace.isContained)))));
                                  const step = (selected: readonly string[], at = output) => ({ config: file, projects: selected, ...(at !== undefined && { attachmentsDir: posix.join(at, 'attachments') }) });
                                  const pools = Record.toEntries(Array.groupBy(group, ({ providers }): string => (providers.length > 0 ? 'browser' : 'node'))).flatMap(([pool, held]) => {
                                      const names = new Set(held.map(Struct.get('project')));
                                      const run = tests.filter((patterns) => names.has(patterns.project) && patterns.rawPatterns.length > 0 && (filesOf(patterns).length > 0 || (benched.length === 0 && Option.isNone(benchExecutor))));
                                      return run.length > 0 ? [{ pool, held, projects: Array.dedupe(run.map(Struct.get('project'))), files: new Set(run.flatMap(filesOf)) }] : [];
                                  });
                                  const buildDeps = builtProjects.length > 0 ? [{ projects: builtProjects, target: targetName('build') }] : [];
                                  const targets = [
                                      ...pools.map(({ pool, held, projects: selected, files }) => {
                                          const mixed = pools.length > 1;
                                          const providers = Array.dedupe(held.flatMap(Struct.get('providers')));
                                          const targetChannels = [targetName('test'), ...(mixed ? [targetName('test', `vitest-${pool}`)] : [])].flatMap((name) =>
                                              decodeTarget(declaredTargets[name]).pipe(
                                                  Option.flatMapNullishOr(({ options: targetOptions }) => targetOptions?.channels),
                                                  Option.getOrElse(Array.empty<typeof Launch.Channel.Type>),
                                              ),
                                          );
                                          const hostBound = [...channels, ...targetChannels].some((channel) => HOST_BOUND_CHANNELS.has(channel));
                                          const stated = step(selected, mixed && output !== undefined ? posix.join(output, pool) : output);
                                          const whole = !mixed && Record.size(grouped) === 1;
                                          const written = Array.dedupe([...Array.fromNullishOr(stated.attachmentsDir), ...[...held.flatMap(Struct.get('written')), ...(whole ? [...(output === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [])].map(relativize)]).filter(NxWorkspace.isContained);
                                          const excluded = [...benches.flatMap(Struct.get('positive')), ...pools.flatMap((other) => [...other.files.difference(files)]).map(escapeGlob)];
                                          return {
                                              verb: 'test',
                                              portable: platforms.includes('linux') && (host === undefined || host === 'browser') && !hostBound && held.every(Struct.get('headless')),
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
                                  return { root, node: { metadata: { technologies: Array.dedupe(['vitest', ...group.flatMap(Struct.get('providers'))]) }, targets }, tsconfigs: configInput.tsconfigs, installed: browserDeps.installed };
                              });
                              const nodes = Record.fromIterableWith(evaluatedSuites, ({ root, node }) => [root, node]);
                              const patternListings = suite.listed
                                  ? [
                                        ...buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive,
                                        ...Record.collect(
                                            Array.groupBy(allPatterns, ({ home }) => home.slice(0, Option.getOrUndefined(String.indexOf(home, '/')))),
                                            (prefix, entries) =>
                                                entries.length >= 2
                                                    ? [
                                                          posix.join(escapeGlob(prefix), '**/vitest.config.{js,mjs,ts,cjs,mts,cts}'),
                                                          ...entries.flatMap(({ home, rawPatterns }) =>
                                                              rawPatterns.flatMap((raw) => {
                                                                  const normalized = normalizePath(raw);
                                                                  return NxWorkspace.isContained(posix.normalize(normalized)) ? [posix.join(escapeGlob(prefix), normalized.startsWith('**/') ? normalized : posix.join('**', normalized))] : Option.toArray(scope(home, raw));
                                                              }),
                                                          ),
                                                      ]
                                                    : entries.flatMap(Struct.get('positive')),
                                        ).flat(),
                                    ]
                                  : allPatterns.flatMap(Struct.get('positive'));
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
