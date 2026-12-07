import { isAbsolute, join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, normalizePath, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Cause, Effect, FileSystem, Option, Record, Result, Schema, String, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKER = fileURLToPath(import.meta.resolve('#/worker'));
const PLATFORM_RUNTIME = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    testTargetName: Schema.optionalKey(Schema.NonEmptyString),
    benchTargetName: Schema.optionalKey(Schema.NonEmptyString),
    cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
});

class BenchmarkGlobs extends Schema.Opaque<BenchmarkGlobs>()(
    Schema.Struct({
        include: Schema.Array(Schema.String),
        exclude: Schema.Array(Schema.String),
        includeSource: Schema.Array(Schema.String),
    }),
) {}

const SuiteProject = Schema.Struct({
    project: Schema.String,
    base: Schema.String,
    benchBase: Schema.String,
    setup: Schema.Array(Schema.String),
    written: Schema.Array(Schema.String),
    providers: Schema.Array(Schema.String),
    benchmark: BenchmarkGlobs,
});

const Reply = Schema.Struct({
    suite: Schema.optionalKey(
        Schema.Struct({
            attachmentsDir: Schema.String,
            reports: Schema.Array(Schema.String),
            triggers: Schema.Array(Schema.String),
            listed: Schema.Boolean,
            projects: Schema.Array(SuiteProject),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const scopePattern = (home: string, pattern: string, relativize: (at: string) => string, isContained: (rel: string) => boolean): string | undefined => {
    if (isAbsolute(pattern)) {
        const rel = relativize(pattern);
        return isContained(rel) ? rel : undefined;
    }
    const normalized = posix.normalize(normalizePath(pattern)).replace(/\/+$/u, '');
    if (!String.isNonEmpty(normalized)) {
        return undefined;
    }
    if (normalized === '.') {
        return home === '.' ? '.' : escapeGlob(home);
    }
    const parts = normalized.split('/');
    const firstDown = parts.findIndex((part) => part !== '..');
    const ups = firstDown === -1 ? parts.length : firstDown;
    const base = ups === 0 ? home : posix.join(home, ...parts.slice(0, ups));
    if (!isContained(base)) {
        return undefined;
    }
    const rest = firstDown === -1 ? '' : parts.slice(firstDown).join('/');
    const prefix = base === '.' ? '' : escapeGlob(base);
    if (rest === '') {
        return prefix === '' ? '.' : prefix;
    }
    return posix.join(prefix, rest);
};

const resolveBenchGlobs = (home: string, benchmark: BenchmarkGlobs, relativize: (at: string) => string, isContained: (rel: string) => boolean) => {
    const [positive, negated] = Array.partition(
        Array.filterMap([...benchmark.include, ...benchmark.includeSource], (raw) => {
            const isNegated = raw.startsWith('!');
            const resolved = scopePattern(home, isNegated ? raw.slice(1) : raw, relativize, isContained);
            return resolved === undefined ? Result.failVoid : Result.succeed([isNegated, resolved] as const);
        }),
        ([isNegated, resolved]) => (isNegated ? Result.fail(resolved) : Result.succeed(resolved)),
    );
    const configured = Array.filterMap(benchmark.exclude, (pattern) => {
        const resolved = pattern.startsWith('**/') ? pattern : scopePattern(home, pattern, relativize, isContained);
        return resolved === undefined ? Result.failVoid : Result.succeed(resolved);
    });
    return { positive: Array.dedupe(positive), exclude: Array.dedupe([...negated, ...configured]) };
};

const expandBenchRequests = (scopedBenches: readonly { readonly scoped: { readonly positive: readonly string[]; readonly exclude: readonly string[] } }[]) =>
    scopedBenches.flatMap(({ scoped }) => {
        const excludeKey = scoped.exclude.join('\0');
        return scoped.positive.map((glob) => ({ excludeKey, exclude: scoped.exclude, glob }));
    });

const selectMatchedBenches = (scopedBenches: readonly { readonly project: string; readonly scoped: { readonly positive: readonly string[]; readonly exclude: readonly string[] } }[], matchedBenchGlobs: ReadonlySet<string>) =>
    Array.filterMap(scopedBenches, ({ project, scoped }) => {
        const excludeKey = scoped.exclude.join('\0');
        return scoped.positive.some((glob) => matchedBenchGlobs.has(`${excludeKey}\0${glob}`)) ? Result.succeed({ project, globs: scoped.positive }) : Result.failVoid;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    worker: import.meta.resolve('#/worker'),
    glob: '**/{vite,vitest}.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'vitest',
    options: Options,
    nodes: Effect.fnUntraced(function* (file, options, context) {
        const { workspaceRoot, configFiles, pluginName, exec, executor, isProject, isContained, ancestors, input, relativize, resolveOutput, multiGlob } = context;
        const fs = yield* FileSystem.FileSystem;
        const folder = posix.dirname(file);
        const isVitestFile = posix.parse(file).name === 'vitest.config';
        const siblingVitest = posix.join(escapeGlob(folder), 'vitest.config.{js,mjs,ts,cjs,mts,cts}');
        if (!isVitestFile && configFiles.some((other) => posix.dirname(other) === folder && posix.parse(other).name === 'vitest.config')) {
            return { sources: [siblingVitest] };
        }
        const { suite, loaded } = yield* evaluate(WORKER, workspaceRoot, file, Reply, { pluginName });
        const baseSources = isVitestFile ? loaded.map(escapeGlob) : [...loaded.map(escapeGlob), siblingVitest];
        if (suite === undefined) {
            return {
                sources: Array.dedupe(baseSources),
                installed: evaluate.findPackages(workspaceRoot, file, ['vite'], loaded).installed,
                environment: ['NODE_ENV'],
            };
        }
        const projects = yield* Effect.forEach(suite.listed || isProject(folder) ? suite.projects : [], ({ base, benchBase, ...project }) => {
            const home = relativize(base);
            const benchHome = relativize(benchBase);
            const folders = suite.listed ? ancestors(posix.join(home, 'package.json')) : [folder];
            return Effect.fromOption(Array.findFirst(folders, isProject), () => new Cause.UnknownError(base, `${file} declares a project under ${home}, which no project root holds`)).pipe(Effect.map((root) => ({ ...project, root, home, benchHome, folders, setup: project.setup.map(relativize) })));
        });
        const grouped = Array.groupBy(projects, Struct.get('root'));
        const singleSuite = Record.size(grouped) === 1;
        const groupedEntries = Record.toEntries(grouped);
        const triggers = suite.triggers.map((glob) => (isAbsolute(glob) ? relativize(glob) : normalizePath(glob))).filter(isContained);
        const roots = new Map(Array.difference(Record.keys(grouped), ancestors(file)).map((root) => [root, root] as const));
        const preparedSuites = groupedEntries.map(([root, group]) => {
            const own = loaded.filter((at) => (findProjectForPath(at, roots) ?? root) === root);
            const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
            const loadedConfigFiles = Array.dedupe([...own, ...setup]);
            const scopedBenches = Array.dedupeWith(
                group.map((entry) => ({ project: entry.project, home: entry.benchHome, scoped: resolveBenchGlobs(entry.benchHome, entry.benchmark, relativize, isContained) })),
                (left, right) => left.project === right.project && left.home === right.home && left.scoped.positive.join('\0') === right.scoped.positive.join('\0') && left.scoped.exclude.join('\0') === right.scoped.exclude.join('\0'),
            );
            return { root, group, setup, loadedConfigFiles, scopedBenches };
        });
        const allConfigFiles = Array.dedupe(preparedSuites.flatMap(Struct.get('loadedConfigFiles')));
        const existingFiles = new Set(yield* Effect.filter(allConfigFiles, (at) => fs.exists(join(workspaceRoot, at)), { concurrency: 'unbounded' }));
        const benchBatches = Record.toEntries(
            Array.groupBy(
                preparedSuites.flatMap(({ scopedBenches }) => expandBenchRequests(scopedBenches)),
                Struct.get('excludeKey'),
            ),
        );
        const matchedBenchGlobs = new Set(
            (yield* Effect.forEach(
                benchBatches,
                Effect.fnUntraced(function* ([excludeKey, items]) {
                    const positives = Array.dedupe(items.map(Struct.get('glob')));
                    const [{ exclude }] = items;
                    const matches = yield* Effect.tryPromise({
                        try: () => multiGlob(positives, exclude),
                        catch: (cause) => new Cause.UnknownError(cause, `${file} failed to scan benchmark files`),
                    });
                    return Iterator.zip([positives, matches])
                        .filter(([, matched]) => Array.isReadonlyArrayNonEmpty(matched))
                        .map(([glob]) => `${excludeKey}\0${glob}`)
                        .toArray();
                }),
                { concurrency: 'unbounded' },
            )).flat(),
        );
        const packagesByFiles = new Map<string, readonly string[]>();
        const sharedJsonCache = new Map();
        const evaluatedSuites = yield* Effect.forEach(
            preparedSuites,
            Effect.fnUntraced(function* ({ root, group, setup, loadedConfigFiles, scopedBenches }) {
                const homes = Array.dedupe(group.flatMap(({ home, benchHome }) => [home, benchHome])).filter((home) => home !== root && isContained(home));
                const attachmentsDir = options.outputPath === undefined ? undefined : posix.join(resolveOutput(options.outputPath, root), 'attachments');
                const shared = singleSuite ? [...(attachmentsDir === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [];
                const written = Array.dedupe([...Array.fromNullishOr(attachmentsDir), ...[...group.flatMap(Struct.get('written')), ...shared].map(relativize)]).filter(isContained);
                const outputs = written.filter((at) => Array.isReadonlyArrayEmpty(Array.intersection(written, ancestors(at)))).map((at) => posix.join('{workspaceRoot}', escapeGlob(at)));
                const globs = Array.dedupe([...homes.map((home) => posix.join(escapeGlob(home), '**/*')), ...triggers]).map((at) => posix.join('{workspaceRoot}', at));
                const existingConfigFiles = loadedConfigFiles.filter((at) => existingFiles.has(at));
                const packagesKey = existingConfigFiles.toSorted().join('\0');
                const packages = packagesByFiles.getOrInsertComputed(packagesKey, () => evaluate.findPackages(workspaceRoot, file, ['vitest'], existingConfigFiles).packages);
                const configInput = yield* evaluate.configInputs({
                    workspaceRoot,
                    root,
                    input: input(root),
                    loaded: loadedConfigFiles,
                    packages,
                    folders: [root, ...setup.map(posix.dirname)],
                    jsonCache: sharedJsonCache,
                });
                const providers = Array.dedupe(group.flatMap(Struct.get('providers')));
                const sharedInputs = Array.dedupe(['default', ...globs, ...configInput.inputs, PLATFORM_RUNTIME, { env: 'NODE_ENV' }]);
                const testTarget: TargetConfiguration = {
                    executor: executor(providers.length > 0 ? 'browser' : 'test'),
                    options: {
                        config: file,
                        projects: Array.dedupe(group.map(Struct.get('project'))),
                        ...(attachmentsDir !== undefined && { attachmentsDir }),
                    },
                    dependsOn: [...configInput.dependsOn],
                    cache: true,
                    inputs: sharedInputs,
                    outputs,
                    metadata: { help: { command: `${exec} vitest run --help`, example: { args: ['--reporter', 'verbose'] } } },
                };
                const benchItems = selectMatchedBenches(scopedBenches, matchedBenchGlobs);
                const benchTarget: TargetConfiguration | undefined =
                    benchItems.length === 0
                        ? undefined
                        : {
                              executor: executor('bench'),
                              options: {
                                  config: file,
                                  projects: Array.dedupe(benchItems.map(Struct.get('project'))),
                                  benchmark: true,
                                  ...(attachmentsDir !== undefined && { attachmentsDir }),
                              },
                              dependsOn: Array.dedupe([...configInput.dependsOn, '^build']),
                              cache: false,
                              parallelism: false,
                              inputs: Array.dedupe([...sharedInputs, ...benchItems.flatMap(Struct.get('globs')).map((at) => posix.join('{workspaceRoot}', at))]),
                              metadata: { help: { command: `${exec} vitest bench --help`, example: { args: ['--reporter', 'verbose'] } } },
                          };
                return {
                    entry: [
                        root,
                        {
                            ...(providers.length > 0 && { metadata: { technologies: Array.dedupe(['vitest', ...providers]) } }),
                            targets: [{ verb: 'test', target: testTarget }, ...(benchTarget === undefined ? [] : [{ verb: 'bench', standalone: true, target: benchTarget }])],
                        },
                    ] as const,
                    benchListings: scopedBenches.flatMap(({ scoped }) => scoped.positive),
                    tsconfigs: configInput.tsconfigs,
                };
            }),
            { concurrency: 'unbounded' },
        );
        const suiteEntries = evaluatedSuites.map(Struct.get('entry'));
        const projectMap = Record.fromEntries(suiteEntries);
        const owner = Option.filter(Array.findFirst(ancestors(file), isProject), () => suiteEntries.length > 0);
        const clean = {
            cacheCommands: [{ command: ['vitest', '--clearCache', '--config', posix.basename(file)] as const, cwd: folder }],
            metadata: {
                description: `Under configuration cache, empties every Vitest cache of ${file}`,
                help: { command: `${exec} vitest --help`, example: { args: ['--clearCache'] } },
            },
        };
        const projectsWithClean = Option.match(owner, {
            onNone: () => projectMap,
            onSome: (ownerRoot) => ({ ...projectMap, [ownerRoot]: { ...projectMap[ownerRoot], clean } }),
        });
        const workspaces = suite.listed ? buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive : [];
        const manifests = ['.', folder, ...projects.flatMap(Struct.get('folders'))].flatMap((at) => [escapeGlob(posix.join(at, 'package.json')), escapeGlob(posix.join(at, 'project.json'))]);
        return {
            projects: projectsWithClean,
            installed: evaluate.findPackages(workspaceRoot, file, ['vitest', 'vite'], loaded).installed,
            sources: Array.dedupe([...baseSources, ...evaluatedSuites.flatMap(Struct.get('tsconfigs')).map(escapeGlob), 'pnpm-workspace.yaml', 'lerna.json', ...workspaces, ...manifests]),
            listings: Array.dedupe(evaluatedSuites.flatMap(Struct.get('benchListings'))),
            environment: ['NODE_ENV'],
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
