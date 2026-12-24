import { realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { isAbsolute, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { getCallSites } from 'node:util';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Number, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REPORTS: Record.ReadonlyRecord<string, string> = { html: 'playwright-report', blob: 'blob-report', perfetto: 'test-results' };
const OWN = new Set([import.meta.url, import.meta.resolve('@rasm/nx/evaluate')].map((at) => fileURLToPath(at)));
const MANAGED_CHANNELS = new Set(['chromium', 'chromium-headless-shell']);

// --- [TYPES] ---------------------------------------------------------------------------

const Server = Schema.Struct({ command: Schema.optional(Schema.String), reuseExistingServer: Schema.optional(Schema.Boolean), env: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)), wait: Schema.optional(Schema.Struct(Struct.Record(['stdout', 'stderr'], Schema.optional(Schema.Unknown)))) });
const Project = Schema.Struct({
    default: Schema.Boolean,
    fullyParallel: Schema.optional(Schema.Boolean),
    project: Schema.Struct({ ...Struct.Record(['name', 'outputDir', 'testDir'], Schema.String), workers: Schema.optional(Schema.Int), testMatch: Schema.optionalKey(Schema.Unknown), use: Schema.optional(Schema.Unknown), webServer: Schema.Array(Server) }),
}).pipe(Schema.is, Schema.declare);
const decodeUse = Schema.decodeUnknownOption(
    Schema.Struct({
        channel: Schema.optional(Schema.String),
        headless: Schema.optional(Schema.Boolean),
        launchOptions: Schema.optional(Schema.Struct({ channel: Schema.optional(Schema.String), executablePath: Schema.optional(Schema.String), headless: Schema.optional(Schema.Boolean) })),
        connectOptions: Schema.optional(Schema.Unknown),
    }),
);
const decodeLoader = Schema.decodeUnknownEffect(
    Schema.Struct({
        config: Schema.Struct({ defaultReporter: Schema.String }),
        cc: Schema.Struct({
            serializeCompilationCache: Schema.declare((input: unknown): input is () => { readonly memoryCache: readonly (readonly [file: string, entry: object])[] } => Predicate.isFunction(input)),
            addToCompilationCache: Schema.declare((input: unknown): input is (payload: { readonly sourceMaps: readonly []; readonly fileDependencies: readonly []; readonly memoryCache: readonly (readonly [file: string, entry: object])[] }) => void => Predicate.isFunction(input)),
        }),
        configLoader: Schema.Struct({ loadConfigFromFile: Schema.declare((input: unknown): input is (file: string) => Promise<unknown> => Predicate.isFunction(input)) }),
        resolveReporterOutputPath: Schema.declare((input: unknown): input is (defaultValue: string, configDir: string, configValue: string | undefined) => string => Predicate.isFunction(input)),
        projectUtils: Schema.Struct({
            collectFilesForProject: Schema.declare((input: unknown): input is (project: typeof Project.Type, fsCache: Map<string, unknown>) => Promise<readonly string[]> => Predicate.isFunction(input)),
            buildProjectsClosure: Schema.declare((input: unknown): input is (projects: readonly (typeof Project.Type)[]) => ReadonlyMap<typeof Project.Type, unknown> => Predicate.isFunction(input)),
        }),
    }),
);
const decodeFull = Schema.decodeUnknownEffect(
    Schema.Struct({
        configDir: Schema.String,
        ...Struct.Record(['globalSetups', 'globalTeardowns'], Schema.Array(Schema.String)),
        webServers: Schema.Array(Server),
        config: Schema.Struct({ workers: Schema.Int, reporter: Schema.Array(Schema.Tuple([Schema.String, Schema.optionalKey(Schema.Unknown)])) }),
        projects: Schema.Array(Project),
    }),
);
const decodeReporter = Schema.decodeUnknownOption(Schema.Struct(Struct.Record(['outputFile', 'outputDir', 'outputFolder'], Schema.optionalKey(Schema.String))));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, workspaceRoot, outputPath, variables = {} }: { readonly entry: string; readonly workspaceRoot: string; readonly outputPath?: string; readonly variables?: Record.ReadonlyRecord<string, string> }) {
    const pwEntry = yield* Effect.try({ try: () => createRequire(entry).resolve('@playwright/test'), catch: (cause) => new Cause.UnknownError(cause, 'resolves no @playwright/test package') });
    const pwRequire: (specifier: string) => unknown = createRequire(pwEntry);
    const modules = yield* Effect.try({ try: (): readonly unknown[] => ['playwright/lib/common', 'playwright/lib/util', 'playwright/lib/runner'].map((specifier) => pwRequire(specifier)), catch: (cause) => new Cause.UnknownError(cause, 'could not load Playwright internal modules') });
    const {
        config: { defaultReporter },
        cc: { addToCompilationCache, serializeCompilationCache },
        configLoader,
        resolveReporterOutputPath,
        projectUtils,
    } = yield* decodeLoader(Object.assign({}, ...modules));
    addToCompilationCache({ sourceMaps: [], fileDependencies: [], memoryCache: serializeCompilationCache().memoryCache.map(([file]) => [file, {}]) });
    const root = realpathSync(workspaceRoot);
    const environment = new Set<string>();
    const track = (key: string | symbol) => {
        Array.fromNullishOr(
            Predicate.isString(key) &&
                !environment.has(key) &&
                getCallSites(200).some(({ scriptName }) => {
                    const at = scriptName.startsWith('file:') ? fileURLToPath(scriptName) : scriptName;
                    return isAbsolute(at) && !OWN.has(at) && NxWorkspace.isWorkspacePath(relative(root, at));
                })
                ? key
                : undefined,
        ).forEach((name) => {
            environment.add(name);
        });
        return key;
    };
    const stated = (key: string | symbol): Option.Option<string> => (Predicate.isString(key) ? Record.get(variables, key) : Option.none());
    const full = yield* Effect.scoped(
        Effect.acquireRelease(
            Effect.sync(() => {
                const originalEnv = process.env;
                Reflect.deleteProperty(process, '__pw_initiator__');
                Object.assign(process, {
                    env: new Proxy(originalEnv, {
                        get: (held, key) => Option.getOrElse(stated(key), (): unknown => Reflect.get(held, track(key))),
                        has: (held, key) => Option.isSome(stated(key)) || Reflect.has(held, track(key)),
                        getOwnPropertyDescriptor: (held, key) => Option.match(stated(key), { onSome: (value) => ({ value, writable: true, enumerable: true, configurable: true }), onNone: () => Reflect.getOwnPropertyDescriptor(held, track(key)) }),
                        set: (held, key, value) => Reflect.set(held, key, value),
                    }),
                });
                return originalEnv;
            }),
            (originalEnv) =>
                Effect.sync(() => {
                    Reflect.deleteProperty(process, '__pw_initiator__');
                    Object.assign(process, { env: originalEnv });
                }),
        ).pipe(Effect.andThen(Effect.tryPromise({ try: () => configLoader.loadConfigFromFile(entry), catch: (cause) => new Cause.UnknownError(cause, 'could not be loaded as a Playwright config') }))),
    );
    const { configDir, globalSetups, globalTeardowns, webServers, config, projects } = yield* decodeFull(full);
    const walked = new Map<string, unknown>();
    const found = yield* Effect.forEach(projects, (project) => Effect.tryPromise({ try: () => projectUtils.collectFilesForProject(project, walked), catch: (cause) => new Cause.UnknownError(cause, `failed to collect test files for project ${project.project.name}`) }));
    const reports = config.reporter.map(([name, options]) => {
        const decoded = Option.getOrUndefined(decodeReporter(options));
        const outputDir = decoded?.outputDir ?? decoded?.outputFolder;
        const preset = Record.get(REPORTS, name);
        const routes = outputPath !== undefined && Option.isSome(preset);
        const folder = Option.map(Option.firstSomeOf([preset, Option.fromUndefinedOr(outputDir)]), (fallback) => resolveReporterOutputPath(fallback, configDir, outputDir));
        return { name, routes, written: Option.toArray(Option.firstSomeOf([Option.map(Option.fromUndefinedOr(decoded?.outputFile), (at) => resolve(configDir, at)), routes ? Option.none() : folder])) };
    });
    const silent = Array.dedupe(reports.flatMap(({ name, routes, written }) => (routes || written.length > 0 ? [] : [name])));
    const allWebServers = [...webServers, ...projects.flatMap(({ project }) => project.webServer)];
    return {
        loaded: Array.dedupe([...globalSetups, ...globalTeardowns]),
        environment: Array.dedupe([...environment, ...(silent.length === 0 ? ['CI'] : [])]),
        routes: Array.dedupe(reports.flatMap(({ name, routes }) => (routes ? [name] : []))),
        reported: Array.dedupe(reports.flatMap(Struct.get('written'))),
        quiet: Array.match(silent, { onEmpty: () => [defaultReporter], onNonEmpty: Function.identity }),
        workers: config.workers,
        webServerCount: allWebServers.length,
        commands: allWebServers.flatMap(({ command, reuseExistingServer, env, wait }) => (reuseExistingServer === true && wait?.stdout === undefined && wait?.stderr === undefined && Record.isEmptyRecord(env ?? {}) ? Array.fromNullishOr(command) : [])),
        suites: Iterator.zip([projects, found])
            .map(([project, files]) => {
                const matchers = project.project.testMatch === undefined ? [] : Array.ensure(project.project.testMatch);
                const { workers = config.workers } = project.project;
                const use = Option.getOrUndefined(decodeUse(project.project.use));
                const channel = use?.launchOptions?.channel ?? use?.channel;
                const headless = (use?.launchOptions?.headless ?? use?.headless) !== false && (channel === undefined || MANAGED_CHANNELS.has(channel)) && use?.launchOptions?.executablePath === undefined && use?.connectOptions === undefined;
                return {
                    ...Struct.pick(project.project, ['name', 'outputDir', 'testDir']),
                    default: project.default,
                    headless,
                    closure: projectUtils
                        .buildProjectsClosure([project])
                        .keys()
                        .map(({ project: { name } }) => name)
                        .toArray(),
                    files: [...files],
                    workers: project.fullyParallel === true ? workers : Number.min(workers, files.length),
                    patterns: matchers.length > 0 && matchers.every(Predicate.isString) ? matchers.map((pattern) => (pattern.startsWith('**/') ? pattern : posix.join('**', pattern))) : ['**/*'],
                };
            })
            .toArray(),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
