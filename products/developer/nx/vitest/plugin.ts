import { existsSync } from 'node:fs';
import { isAbsolute, join, posix } from 'node:path';
import { escapeGlob, normalizePath, readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
import { Array, Cause, Effect, Equal, FileSystem, HashMap, HashSet, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLAYWRIGHT_CONFIG_FILES = ['playwright.config.ts', 'playwright.config.mts', 'playwright.config.cts', 'playwright.config.js', 'playwright.config.mjs', 'playwright.config.cjs'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['outputPath', 'baselinesPath', 'ledgerPath', 'suiteArtifactsPath'], Schema.optionalKey(Schema.NonEmptyString)))) {}

const ProjectHost = Schema.Struct({
    metadata: Schema.optionalKey(Schema.Struct({ host: Schema.optionalKey(Schema.NonEmptyString) })),
    tags: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ executor: Schema.optionalKey(Schema.String) }))),
});
const PackageHost = Schema.Struct({ nx: Schema.optionalKey(ProjectHost) });

class FilePatterns extends Schema.Opaque<FilePatterns>()(Schema.Struct({ include: Schema.Array(Schema.String), exclude: Schema.Array(Schema.String), includeSource: Schema.Array(Schema.String).pipe(Schema.withDecodingDefault(Effect.succeed([]))) })) {}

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
                    benchmark: FilePatterns,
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
    technology: 'vitest',
    options: Options,
    nodes: Effect.fnUntraced(function* (_missed, { workspaceRoot, configFiles, pluginName, nxJsonConfiguration, options, exec, executor, targetName, targetGlob, isProject, input, readJson, relativize, resolveOutput, glob, platformInput }) {
        const [{ buildPackageJsonPatterns, findProjectForPath }, { evaluate }] = yield* Effect.all([Effect.promise(() => import('@nx/devkit/internal')), Effect.promise(() => import('@rasm/nx/worker/evaluate'))], { concurrency: 'unbounded' });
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
                                  installed: evaluate.findPackages({ workspaceRoot, file, specifiers: ['vite'], loaded: evaluated.loaded }).installed,
                                  environment: ['NODE_ENV'],
                              }),
                          onSome: Effect.fnUntraced(function* (suite) {
                              const fs = yield* FileSystem.FileSystem;
                              const scope = (home: string, pattern: string) => {
                                  const [ups, down] = Array.span(posix.normalize(normalizePath(pattern)).split('/'), (part) => part === '..');
                                  return isAbsolute(pattern) ? Option.liftPredicate(relativize(pattern), paths.isContained) : Option.map(Option.liftPredicate(posix.join(home, ...ups), paths.isContained), (base) => posix.join(escapeGlob(base), ...down));
                              };
                              const projects = yield* Effect.forEach(suite.listed || isProject(folder) ? suite.projects : [], ({ base, loaded, ...project }) => {
                                  const home = relativize(base);
                                  const folders = suite.listed ? paths.ancestors(posix.join(home, 'package.json')) : [folder];
                                  return Effect.fromOption(Array.findFirst(folders, isProject), () => new Cause.UnknownError(base, `${file} declares a project under ${home}, which no project root holds`)).pipe(
                                      Effect.map((root) => ({ ...project, root, home, loaded: loaded.map(relativize), folders, setup: project.setup.map(relativize) })),
                                  );
                              });
                              const grouped = Array.groupBy(projects, Struct.get('root'));
                              const triggers = suite.triggers.map((trigger) => (isAbsolute(trigger) ? relativize(trigger) : normalizePath(trigger))).filter(paths.isContained);
                              const roots = new Map(Array.difference(Record.keys(grouped), paths.ancestors(file)).map((root) => [root, root]));
                              const patterns = (project: string, home: string, config: FilePatterns) => {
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
                                      loadedConfigFiles: Array.dedupe([...evaluated.loaded.filter((at) => (findProjectForPath(at, roots) ?? root) === root), ...group.flatMap(Struct.get('loaded')).filter((at) => (findProjectForPath(at, roots) ?? root) === root), ...setup]),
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
                              const packagesByFiles = HashMap.fromIterable(
                                  Array.dedupeWith(
                                      prepared.map(({ loadedConfigFiles }) => loadedConfigFiles.filter((at) => existingFiles.has(at))),
                                      (left, right) => Equal.equals(HashSet.fromIterable(left), HashSet.fromIterable(right)),
                                  ).map((files) => [HashSet.fromIterable(files), evaluate.findPackages({ workspaceRoot, file, specifiers: ['vitest'], loaded: files }).packages] as const),
                              );
                              const sharedJsonCache = new Map();
                              const evaluatedSuites = yield* Effect.forEach(
                                  prepared,
                                  Effect.fnUntraced(function* ({ root, group, setup, loadedConfigFiles, benches, tests }) {
                                      const attachmentsDir = UndefinedOr.map(options.outputPath, (template) => posix.join(resolveOutput(template, root), 'attachments'));
                                      const written = Array.dedupe([...Array.fromNullishOr(attachmentsDir), ...[...group.flatMap(Struct.get('written')), ...(Record.size(grouped) === 1 ? [...(attachmentsDir === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [])].map(relativize)]).filter(
                                          paths.isContained,
                                      );
                                      const configInput = yield* evaluate.configInputs({
                                          workspaceRoot,
                                          root,
                                          input: input(root),
                                          loaded: loadedConfigFiles,
                                          packages: HashMap.getUnsafe(packagesByFiles, HashSet.fromIterable(loadedConfigFiles.filter((at) => existingFiles.has(at)))),
                                          folders: [root, ...setup.map(posix.dirname)],
                                          codegen: targetGlob('codegen'),
                                          jsonCache: sharedJsonCache,
                                      });
                                      const providers = Array.dedupe(group.flatMap(Struct.get('providers')));
                                      const hasSiblingPlaywright = PLAYWRIGHT_CONFIG_FILES.some((name) => existsSync(join(workspaceRoot, root, name)));
                                      const testRootInput = 'test' in (nxJsonConfiguration.namedInputs ?? {}) ? 'test' : 'default';
                                      const sharedInputs = Array.dedupe([
                                          ...group
                                              .map(Struct.get('home'))
                                              .filter((home) => home !== root && paths.isContained(home))
                                              .map((home) => paths.fileset(home, '**/*')),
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
                                      const declaredMeta = Option.orElse(readJson(posix.join(root, 'project.json'), ProjectHost), () => readJson(posix.join(root, 'package.json'), PackageHost).pipe(Option.flatMapNullishOr(Struct.get('nx'))));
                                      const declaredBenchExecutor = Option.flatMapNullishOr(declaredMeta, ({ targets }) => targets?.[targetName('bench')]?.executor).pipe(Option.getOrUndefined);
                                      const inferBench = benched.length > 0 && (declaredBenchExecutor === undefined || declaredBenchExecutor === executor('bench'));
                                      const host = Option.flatMapNullishOr(declaredMeta, ({ metadata }) => metadata?.host).pipe(Option.getOrUndefined);
                                      const declaredTags = Option.flatMapNullishOr(declaredMeta, Struct.get('tags')).pipe(Option.getOrElse(Array.empty<string>));
                                      const benchmarkProject = Option.firstSomeOf([Array.head(benched).pipe(Option.map(Struct.get('project'))), Option.fromUndefinedOr(declaredBenchExecutor), Array.findFirst(declaredTags, (tag) => tag === 'bench:host' || tag === 'bench:headless')]);
                                      const testProjects = Array.dedupe(Option.match(benchmarkProject, { onNone: () => tests, onSome: () => tested }).map(Struct.get('project')));
                                      const benchOutputDir = UndefinedOr.map(options.outputPath, (template) => posix.join(resolveOutput(template, root), 'bench'));
                                      const benchTag = host !== undefined || declaredTags.includes('bench:host') ? 'bench:host' : 'bench:headless';
                                      const durable = declaredTags.includes(benchTag);
                                      const hub = posix.dirname(root);
                                      const baselinesDir = UndefinedOr.map(options.baselinesPath, (template) => resolveOutput(template, root)) ?? (durable ? posix.join(hub, 'baselines') : undefined);
                                      const ledgerPath = UndefinedOr.map(options.ledgerPath, (template) => resolveOutput(template, root)) ?? (durable ? posix.join(hub, 'ledger', 'decision.tsv') : undefined);
                                      const suiteArtifactsDir = UndefinedOr.map(options.suiteArtifactsPath, (template) => resolveOutput(template, root)) ?? (durable && host !== undefined ? posix.join('.artifacts', 'bench', host) : undefined);
                                      return {
                                          root,
                                          node: {
                                              ...(providers.length > 0 && { metadata: { technologies: Array.dedupe(['vitest', ...providers]) } }),
                                              ...(benched.length > 0 && { tags: [benchTag] }),
                                              targets: [
                                                  ...(testProjects.length === 0
                                                      ? []
                                                      : [
                                                            {
                                                                verb: 'test',
                                                                ...(hasSiblingPlaywright && { tool: 'vitest' }),
                                                                target: {
                                                                    executor: executor(providers.length > 0 ? 'browser' : 'test'),
                                                                    options: {
                                                                        config: file,
                                                                        projects: testProjects,
                                                                        ...(attachmentsDir !== undefined && { attachmentsDir }),
                                                                    },
                                                                    dependsOn: [...configInput.dependsOn],
                                                                    cache: true,
                                                                    inputs: Array.dedupe([testRootInput, ...sharedInputs, ...benches.flatMap(Struct.get('positive')).map((at) => `!${posix.join('{workspaceRoot}', at)}`)]),
                                                                    outputs: written.filter((at) => Array.isReadonlyArrayEmpty(Array.intersection(written, paths.ancestors(at)))).map((at) => paths.fileset(at)),
                                                                    metadata: { help: { command: `${exec()} vitest run --help`, example: { args: ['--reporter', 'verbose'] } } },
                                                                },
                                                            },
                                                        ]),
                                                  ...(inferBench
                                                      ? [
                                                            {
                                                                verb: 'bench',
                                                                standalone: true,
                                                                target: {
                                                                    executor: executor('bench'),
                                                                    options: {
                                                                        config: file,
                                                                        projects: Array.dedupe(benched.map(Struct.get('project'))),
                                                                        benchmark: true,
                                                                        ...(attachmentsDir !== undefined && { attachmentsDir }),
                                                                        ...(benchOutputDir !== undefined && { outputDir: benchOutputDir }),
                                                                        ...(baselinesDir !== undefined && { baselinesDir }),
                                                                        ...(ledgerPath !== undefined && { ledgerPath }),
                                                                        ...(suiteArtifactsDir !== undefined && { suiteArtifactsDir }),
                                                                        ...(host !== undefined && { ecosystem: host }),
                                                                    },
                                                                    configurations: {
                                                                        update: { updateBaseline: true },
                                                                        smoke: { smoke: true },
                                                                    },
                                                                    dependsOn: Array.dedupe([...configInput.dependsOn, `^${targetGlob('build')}`]),
                                                                    cache: false,
                                                                    parallelism: false,
                                                                    inputs: Array.dedupe(['default', ...sharedInputs, ...benched.flatMap(Struct.get('positive')).map((at) => posix.join('{workspaceRoot}', at))]),
                                                                    metadata: { help: { command: `${exec()} vitest bench --help`, example: { args: ['--reporter', 'verbose'] } } },
                                                                },
                                                            },
                                                        ]
                                                      : []),
                                              ],
                                          },
                                          tsconfigs: configInput.tsconfigs,
                                      };
                                  }),
                                  { concurrency: 'unbounded' },
                              );
                              const nodes = Record.fromIterableWith(evaluatedSuites, ({ root, node }) => [root, node]);
                              return {
                                  projects: Array.findFirst(paths.ancestors(file), isProject).pipe(
                                      Option.filter(() => evaluatedSuites.length > 0),
                                      Option.match({
                                          onNone: () => nodes,
                                          onSome: (owner) => ({
                                              ...nodes,
                                              [owner]: {
                                                  ...nodes[owner],
                                                  clean: {
                                                      cacheCommands: [{ command: Array.make('vitest', '--clearCache', '--config', posix.basename(file)), cwd: folder }],
                                                      metadata: {
                                                          description: `Under configuration cache, empties every Vitest cache of ${file}`,
                                                          help: { command: `${exec()} vitest --help`, example: { args: ['--clearCache'] } },
                                                      },
                                                  },
                                              },
                                          }),
                                      }),
                                  ),
                                  installed: evaluate.findPackages({ workspaceRoot, file, specifiers: ['vitest', 'vite'], loaded: evaluated.loaded }).installed,
                                  sources: Array.dedupe([
                                      ...baseSources,
                                      ...evaluatedSuites.flatMap(Struct.get('tsconfigs')).map(escapeGlob),
                                      ...paths.WORKSPACE_MANIFESTS,
                                      ...prepared.map(({ root }) => posix.join(escapeGlob(root), 'playwright.config.{js,mjs,ts,cjs,mts,cts}')),
                                      ...(suite.listed ? buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive : []),
                                      ...[...paths.ancestors(file), ...projects.flatMap(Struct.get('folders'))].flatMap((at) => [escapeGlob(posix.join(at, 'package.json')), escapeGlob(posix.join(at, 'project.json'))]),
                                  ]),
                                  listings: Array.dedupe(
                                      suite.listed
                                          ? Record.collect(
                                                Array.groupBy(
                                                    prepared.flatMap(({ benches, tests }) => [...benches, ...tests]),
                                                    ({ home }) => (home === '.' ? '.' : (home.split('/')[0] ?? home)),
                                                ),
                                                (prefix, entries) =>
                                                    entries.length >= 2
                                                        ? [
                                                              ...entries.flatMap(({ home, rawPatterns }) =>
                                                                  rawPatterns.flatMap((raw) => {
                                                                      const normalized = normalizePath(raw);
                                                                      return !isAbsolute(raw) && !posix.normalize(normalized).startsWith('..') ? [posix.join(escapeGlob(prefix), normalized.startsWith('**/') ? normalized : posix.join('**', normalized))] : Option.toArray(scope(home, raw));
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
