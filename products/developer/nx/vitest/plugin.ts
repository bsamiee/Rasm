import { isAbsolute, join, posix } from 'node:path';
import { escapeGlob, normalizePath, readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, FileSystem, HashMap, Option, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['outputPath', 'baselinesPath', 'ledgerPath', 'suiteArtifactsPath'], Schema.optionalKey(Schema.NonEmptyString)))) {}

const ProjectHost = Schema.Struct({
    metadata: Schema.optionalKey(Schema.Struct({ host: Schema.optionalKey(Schema.NonEmptyString) })),
    tags: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
});
const PackageHost = Schema.Struct({ nx: ProjectHost });
const decodeTarget = Schema.decodeUnknownOption(Schema.Struct({ executor: Schema.String }));

const FilePatterns = Schema.Struct({ include: Schema.Array(Schema.String), exclude: Schema.Array(Schema.String), includeSource: Schema.Array(Schema.String).pipe(Schema.withDecodingDefault(Effect.succeed([]))) });

const Reply = Schema.Struct({
    suite: Schema.OptionFromOptionalKey(
        Schema.Struct({
            attachmentsDir: Schema.String,
            reports: Schema.Array(Schema.String),
            triggers: Schema.Array(Schema.String),
            listed: Schema.Boolean,
            projects: Schema.Array(
                Schema.Struct({
                    project: Schema.String,
                    base: Schema.String,
                    loaded: Schema.Array(Schema.String),
                    setup: Schema.Array(Schema.String),
                    written: Schema.Array(Schema.String),
                    providers: Schema.Array(Schema.String),
                    benchmark: Schema.Struct({ ...FilePatterns.fields, provider: Schema.optionalKey(Schema.String) }),
                    test: FilePatterns,
                }),
            ),
        }),
    ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/{vite,vitest}.config.{js,mjs,ts,cjs,mts,cts}',
    options: Options,
    nodes: Effect.fnUntraced(function* (_missed, { workspaceRoot, configFiles, pluginName, nxJsonConfiguration, options, exec, executor, nxExecutor, targetName, isProject, input, readJson, relativize, resolveOutput, glob, platformInput, readDeclaredTargets }) {
        const [{ buildPackageJsonPatterns, findProjectForPath }, { evaluate }] = yield* Effect.all([Effect.promise(() => import('@nx/devkit/internal')), Effect.promise(() => import('@rasm/nx/evaluate'))], { concurrency: 'unbounded' });
        return (file: string) => {
            const folder = posix.dirname(file);
            const isVitestFile = posix.parse(file).name === 'vitest.config';
            const siblingVitest = posix.join(escapeGlob(folder), 'vitest.config.{js,mjs,ts,cjs,mts,cts}');
            return !isVitestFile && configFiles.some((other) => posix.dirname(other) === folder && posix.parse(other).name === 'vitest.config')
                ? { sources: [siblingVitest] }
                : Effect.gen(function* () {
                      const evaluated = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: Reply, source: { workspaceRoot, file }, task: { pluginName } });
                      const baseSources = [...evaluated.loaded.map(escapeGlob), ...(isVitestFile ? [] : [siblingVitest])];
                      return yield* Option.match(evaluated.suite, {
                          onNone: () =>
                              Effect.succeed({
                                  sources: Array.dedupe(baseSources),
                                  installed: NxWorkspace.findPackages({ workspaceRoot, file, specifiers: ['vite'], loaded: evaluated.loaded }).installed,
                                  environment: ['NODE_ENV'],
                              }),
                          onSome: Effect.fnUntraced(function* (suite) {
                              const fs = yield* FileSystem.FileSystem;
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
                              const codegen = targetName('codegen');
                              const providerFile = ({ benchmark }: (typeof projects)[number]) => Array.fromNullishOr(benchmark.provider).map(relativize).filter(NxWorkspace.isContained);
                              const providerImports = new Map(Array.dedupe(projects.flatMap(providerFile)).map((provider) => [provider, NxWorkspace.imports({ workspaceRoot, file: provider }).static.workspace]));
                              const triggers = suite.triggers.map((trigger) => (isAbsolute(trigger) ? relativize(trigger) : normalizePath(trigger))).filter(NxWorkspace.isContained);
                              const roots = new Map(Array.difference(Record.keys(grouped), NxWorkspace.ancestors(file)).map((root) => [root, root]));
                              const patterns = (project: string, home: string, config: typeof FilePatterns.Type) => {
                                  const [kept, negated] = Array.partition([...config.include, ...config.includeSource], (raw) => (raw.startsWith('!') ? Result.fail(raw.slice(1)) : Result.succeed(raw)));
                                  return {
                                      project,
                                      home,
                                      rawPatterns: Array.dedupe(kept),
                                      positive: Array.dedupe(kept.flatMap((raw) => Option.toArray(scope(home, raw)))),
                                      exclude: Array.dedupe([...negated.flatMap((raw) => Option.toArray(scope(home, raw))), ...config.exclude.flatMap((pattern) => (pattern.startsWith('**/') ? [pattern] : Option.toArray(scope(home, pattern))))]),
                                  };
                              };
                              const prepared = Record.collect(grouped, (root, group) => {
                                  const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
                                  return {
                                      root,
                                      group,
                                      setup,
                                      loadedConfigFiles: Array.dedupe([...[...evaluated.loaded, ...group.flatMap(Struct.get('loaded'))].filter((at) => (findProjectForPath(at, roots) ?? root) === root), ...setup]),
                                      benches: Array.dedupe(group.map(({ project, home, benchmark }) => patterns(project, home, benchmark))),
                                      tests: Array.dedupe(group.map(({ project, home, test }) => patterns(project, home, test))),
                                  };
                              });
                              const existingFiles = new Set(yield* Effect.filter(Array.dedupe(prepared.flatMap(Struct.get('loadedConfigFiles'))), (at) => fs.exists(join(workspaceRoot, at)), { concurrency: 'unbounded' }));
                              const positivesByExclude = Array.reduce(
                                  prepared.flatMap(({ benches, tests }) => [...benches, ...tests]),
                                  HashMap.empty<readonly string[], readonly string[]>(),
                                  (held, { exclude, positive }) => HashMap.modifyAt(held, exclude, (prior) => prior.pipe(Option.getOrElse(Array.empty<string>), Array.appendAll(positive), Array.dedupe, Option.some)),
                              );
                              const matched = HashMap.fromIterable(
                                  yield* Effect.forEach(
                                      HashMap.toEntries(positivesByExclude).filter(([, positives]) => Array.isReadonlyArrayNonEmpty(positives)),
                                      Effect.fnUntraced(function* ([exclude, positives]) {
                                          const matches = yield* glob(positives, exclude);
                                          return [
                                              exclude,
                                              new Set(
                                                  Iterator.zip([positives, matches])
                                                      .filter(([, found]) => Array.isReadonlyArrayNonEmpty(found))
                                                      .map(([pattern]) => pattern),
                                              ),
                                          ] as const;
                                      }),
                                      { concurrency: 'unbounded' },
                                  ),
                              );
                              const sharedJsonCache = new Map();
                              const testRootInput = 'test' in (nxJsonConfiguration.namedInputs ?? {}) ? 'test' : 'default';
                              const evaluatedSuites = prepared.map(({ root, group, setup, loadedConfigFiles, benches, tests }) => {
                                  const output = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, root));
                                  const attachmentsDir = UndefinedOr.map(output, (at) => posix.join(at, 'attachments'));
                                  const written = Array.dedupe([...Array.fromNullishOr(attachmentsDir), ...[...group.flatMap(Struct.get('written')), ...(Record.size(grouped) === 1 ? [...(attachmentsDir === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [])].map(relativize)]).filter(
                                      NxWorkspace.isContained,
                                  );
                                  const declared = readDeclaredTargets(root);
                                  const configInput = NxWorkspace.configInputs({
                                      workspaceRoot,
                                      root,
                                      input: input(root),
                                      loaded: loadedConfigFiles,
                                      packages: NxWorkspace.findPackages({ workspaceRoot, file, specifiers: ['vitest'], loaded: loadedConfigFiles.filter((at) => existingFiles.has(at)) }).packages,
                                      folders: [root, ...setup.map(posix.dirname)],
                                      codegen,
                                      jsonCache: sharedJsonCache,
                                  });
                                  const providers = Array.dedupe(group.flatMap(Struct.get('providers')));
                                  const hasSiblingPlaywright = NxWorkspace.hasConfig(join(workspaceRoot, root), 'playwright');
                                  const sharedInputs = Array.dedupe([
                                      ...group
                                          .map(Struct.get('home'))
                                          .filter((home) => home !== root && NxWorkspace.isContained(home))
                                          .map((home) => NxWorkspace.fileset(home, '**/*')),
                                      ...triggers.map((trigger) => posix.join('{workspaceRoot}', trigger)),
                                      ...configInput.inputs,
                                      platformInput,
                                      { env: 'NODE_ENV' },
                                  ]);
                                  const hasMatches = ({ positive, exclude }: ReturnType<typeof patterns>) =>
                                      matched.pipe(
                                          HashMap.get(exclude),
                                          Option.exists((found) => positive.some((pattern) => found.has(pattern))),
                                      );
                                  const benched = benches.filter(hasMatches);
                                  const tested = tests.filter(hasMatches);
                                  const stated = Option.orElse(readJson(posix.join(root, 'project.json'), ProjectHost), () => readJson(posix.join(root, 'package.json'), PackageHost).pipe(Option.map(Struct.get('nx'))));
                                  const host = Option.flatMapNullishOr(stated, ({ metadata }) => metadata?.host).pipe(Option.getOrUndefined);
                                  const tags = Option.match(stated, { onNone: Array.empty<string>, onSome: Struct.get('tags') });
                                  const benchExecutor = decodeTarget(declared[targetName('bench')]).pipe(Option.map(Struct.get('executor')));
                                  const benchmarkProviders = Array.dedupe(group.flatMap(providerFile));
                                  const providerCodegen = Array.dedupe(
                                      benchmarkProviders
                                          .flatMap((provider) => providerImports.get(provider) ?? [])
                                          .filter(({ root: dependency }) => codegen in readDeclaredTargets(dependency))
                                          .map(Struct.get('name')),
                                  );
                                  const benchmarking = benched.length > 0 || Option.isSome(benchExecutor) || tags.some((tag) => tag === 'bench:host' || tag === 'bench:headless');
                                  const testProjects = Array.dedupe((benchmarking ? tested : tests).flatMap(({ project, rawPatterns }) => (rawPatterns.length > 0 ? [project] : [])));
                                  const step = (selected: readonly string[]) => ({ config: file, projects: selected, ...(attachmentsDir !== undefined && { attachmentsDir }) });
                                  const testStep = { executor: executor(providers.length > 0 ? 'browser' : 'test'), options: step(testProjects) };
                                  const rows = [
                                      {
                                          verb: 'test',
                                          command: 'run',
                                          inferred: testProjects.length > 0,
                                          merge: hasSiblingPlaywright,
                                          inputs: [testRootInput, ...sharedInputs, ...benches.flatMap(Struct.get('positive')).map((at) => `!${posix.join('{workspaceRoot}', at)}`)],
                                          target: {
                                              ...(hasSiblingPlaywright ? { executor: nxExecutor('run'), options: { commands: [testStep] } } : testStep),
                                              cache: true,
                                              outputs: written.filter((at) => Array.isReadonlyArrayEmpty(Array.intersection(written, NxWorkspace.ancestors(at)))).map((at) => NxWorkspace.fileset(at)),
                                          },
                                      },
                                      {
                                          verb: 'bench',
                                          command: 'bench',
                                          inferred: benched.length > 0 && !Option.exists(benchExecutor, (named) => named !== executor('bench')),
                                          merge: false,
                                          inputs: ['default', ...sharedInputs, ...benchmarkProviders.map((at) => NxWorkspace.fileset(at)), ...benched.flatMap(Struct.get('positive')).map((at) => posix.join('{workspaceRoot}', at))],
                                          target: {
                                              executor: executor('bench'),
                                              options: {
                                                  ...step(Array.dedupe(benched.map(Struct.get('project')))),
                                                  ...(output !== undefined && { outputDir: posix.join(output, 'bench') }),
                                                  ...NxWorkspace.benchmarkPaths({ root }, { options, resolveOutput }),
                                                  ...(options.suiteArtifactsPath !== undefined && { suiteArtifactsDir: resolveOutput(options.suiteArtifactsPath, root) }),
                                                  ...(host !== undefined && { ecosystem: host }),
                                              },
                                              configurations: { update: { updateBaseline: true }, smoke: { smoke: true }, paired: { paired: true } },
                                              dependsOn: providerCodegen.length > 0 ? [{ projects: providerCodegen, target: codegen }] : [],
                                              cache: false,
                                              parallelism: false,
                                          },
                                      },
                                  ];
                                  return {
                                      root,
                                      node: {
                                          metadata: { technologies: Array.dedupe(['vitest', ...providers]) },
                                          ...(benched.length > 0 && { tags: [host !== undefined || tags.includes('bench:host') ? 'bench:host' : 'bench:headless'] }),
                                          targets: rows
                                              .values()
                                              .filter(Struct.get('inferred'))
                                              .map(({ verb, command, merge, inputs, target }) => ({
                                                  verb,
                                                  merge,
                                                  target: {
                                                      ...target,
                                                      dependsOn: [...configInput.dependsOn, ...(target.dependsOn ?? [])],
                                                      inputs: Array.dedupe(inputs),
                                                      metadata: { technologies: ['vitest'], help: Plugin.help(`${exec()} vitest ${command} --help`, '--reporter', 'verbose') },
                                                  },
                                              }))
                                              .toArray(),
                                      },
                                      tsconfigs: configInput.tsconfigs,
                                  };
                              });
                              const nodes = Record.fromIterableWith(evaluatedSuites, ({ root, node }) => [root, node]);
                              return {
                                  projects: Option.match(evaluatedSuites.length > 0 ? Array.findFirst(NxWorkspace.ancestors(file), isProject) : Option.none(), {
                                      onNone: () => nodes,
                                      onSome: (owner) => ({
                                          ...nodes,
                                          [owner]: {
                                              ...nodes[owner],
                                              clean: {
                                                  cacheCommands: [{ command: Array.make('vitest', '--clearCache', '--config', posix.basename(file)), cwd: folder }],
                                                  metadata: {
                                                      description: `Under configuration cache, empties every Vitest cache of ${file}`,
                                                      help: Plugin.help(`${exec()} vitest --help`, '--clearCache'),
                                                  },
                                              },
                                          },
                                      }),
                                  }),
                                  installed: NxWorkspace.findPackages({ workspaceRoot, file, specifiers: ['vitest', 'vite'], loaded: evaluated.loaded }).installed,
                                  sources: Array.dedupe([
                                      ...baseSources,
                                      ...evaluatedSuites.flatMap(Struct.get('tsconfigs')).map(escapeGlob),
                                      ...providerImports.keys().map(escapeGlob),
                                      ...providerImports.values().flatMap((dependencies) => dependencies.flatMap(({ root }) => ['package.json', 'project.json'].map((name) => escapeGlob(posix.join(root, name))))),
                                      ...NxWorkspace.MANIFESTS,
                                      ...prepared.map(({ root }) => posix.join(escapeGlob(root), 'playwright.config.{js,mjs,ts,cjs,mts,cts}')),
                                      ...(suite.listed ? buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive : []),
                                      ...[...NxWorkspace.ancestors(file), ...projects.flatMap(Struct.get('folders'))].flatMap((at) => [escapeGlob(posix.join(at, 'package.json')), escapeGlob(posix.join(at, 'project.json'))]),
                                  ]),
                                  listings: Array.dedupe(
                                      suite.listed
                                          ? Record.collect(
                                                Array.groupBy(
                                                    prepared.flatMap(({ benches, tests }) => [...benches, ...tests]),
                                                    ({ home }) => home.slice(0, Option.getOrUndefined(String.indexOf(home, '/'))),
                                                ),
                                                (prefix, entries) =>
                                                    entries.length >= 2
                                                        ? [
                                                              ...entries.flatMap(({ home, rawPatterns }) =>
                                                                  rawPatterns.flatMap((raw) => {
                                                                      const normalized = normalizePath(raw);
                                                                      return NxWorkspace.isContained(posix.normalize(normalized)) ? [posix.join(escapeGlob(prefix), normalized.startsWith('**/') ? normalized : posix.join('**', normalized))] : Option.toArray(scope(home, raw));
                                                                  }),
                                                              ),
                                                              posix.join(escapeGlob(prefix), '**/vitest.config.{js,mjs,ts,cjs,mts,cts}'),
                                                          ]
                                                        : entries.flatMap(Struct.get('positive')),
                                            ).flat()
                                          : prepared.flatMap(({ benches, tests }) => [...benches, ...tests].flatMap(Struct.get('positive'))),
                                  ),
                                  environment: ['NODE_ENV'],
                              };
                          }),
                      });
                  });
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
