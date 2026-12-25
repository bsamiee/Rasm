import { realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, isAbsolute, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { getCallSites } from 'node:util';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Number, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REPORT_FOLDERS: Record.ReadonlyRecord<string, string> = { html: 'playwright-report', blob: 'blob-report', perfetto: 'test-results' };
const OWN_MODULES = new Set([import.meta.url, import.meta.resolve('@rasm/nx/evaluate')].map((url) => fileURLToPath(url)));

// --- [TYPES] ---------------------------------------------------------------------------

const Server = Schema.Struct({ command: Schema.optional(Schema.String), reuseExistingServer: Schema.optional(Schema.Boolean), env: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)), wait: Schema.optional(Schema.Struct(Struct.Record(['stdout', 'stderr'], Schema.optional(Schema.Unknown)))) });
const Project = Schema.Struct({
    default: Schema.Boolean,
    fullyParallel: Schema.optional(Schema.Boolean),
    project: Schema.Struct({ ...Struct.Record(['name', 'outputDir', 'testDir'], Schema.String), workers: Schema.optional(Schema.Int), testMatch: Schema.optionalKey(Schema.Unknown), webServer: Schema.Array(Server) }),
}).pipe(Schema.is, Schema.declare);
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

const resolvePlaywrightConfig = Effect.fnUntraced(function* ({ entry, workspaceRoot, variables }: { readonly entry: string; readonly workspaceRoot: string; readonly variables: Record.ReadonlyRecord<string, string> }) {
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
    const loader = dirname(createRequire(pwEntry).resolve('playwright/package.json'));
    const isConfigured = (path: string) => isAbsolute(path) && !OWN_MODULES.has(path) && NxWorkspace.isWorkspacePath(relative(root, path));
    const environment = new Set<string>();
    const track = (key: string | symbol) => {
        Array.fromNullishOr(
            Predicate.isString(key) &&
                !environment.has(key) &&
                !Record.has(variables, key) &&
                Array.findFirst(
                    getCallSites(200).map(({ scriptName }) => (scriptName.startsWith('file:') ? fileURLToPath(scriptName) : scriptName)),
                    (path) => isConfigured(path) || NxWorkspace.isContained(relative(loader, path)),
                ).pipe(Option.exists(isConfigured))
                ? key
                : undefined,
        ).forEach((name) => {
            environment.add(name);
        });
        return key;
    };
    Object.assign(process.env, variables);
    const full = yield* Effect.scoped(
        Effect.acquireRelease(
            Effect.sync(() => {
                const originalEnv = process.env;
                Reflect.deleteProperty(process, '__pw_initiator__');
                Object.assign(process, {
                    env: new Proxy(originalEnv, {
                        get: (target, key): unknown => Reflect.get(target, track(key)),
                        has: (target, key) => Reflect.has(target, track(key)),
                        getOwnPropertyDescriptor: (target, key) => Reflect.getOwnPropertyDescriptor(target, track(key)),
                        set: (target, key, value) => Reflect.set(target, key, value),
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
    const fsCache = new Map<string, unknown>();
    const projectFiles = yield* Effect.forEach(projects, (project) => Effect.tryPromise({ try: () => projectUtils.collectFilesForProject(project, fsCache), catch: (cause) => new Cause.UnknownError(cause, `failed to collect test files for project ${project.project.name}`) }));
    const reporters = config.reporter.map(([name, options]) => {
        const decoded = Option.getOrUndefined(decodeReporter(options));
        const outputDir = decoded?.outputDir ?? decoded?.outputFolder;
        const preset = Record.get(REPORT_FOLDERS, name);
        const routes = !Record.isEmptyReadonlyRecord(variables) && Option.isSome(preset);
        const folder = Option.map(Option.firstSomeOf([preset, Option.fromUndefinedOr(outputDir)]), (fallback) => resolveReporterOutputPath(fallback, configDir, outputDir));
        return { name, routes, reportPaths: Option.toArray(Option.firstSomeOf([Option.map(Option.fromUndefinedOr(decoded?.outputFile), (outputFile) => resolve(configDir, outputFile)), routes ? Option.none() : folder])) };
    });
    const silent = Array.dedupe(reporters.flatMap(({ name, routes, reportPaths }) => (routes || reportPaths.length > 0 ? [] : [name])));
    const allWebServers = [...webServers, ...projects.flatMap(({ project }) => project.webServer)];
    return {
        loaded: [...globalSetups, ...globalTeardowns],
        environment: [...environment, ...(silent.length === 0 ? ['CI'] : [])],
        routes: reporters.flatMap(({ name, routes }) => (routes ? [name] : [])),
        reports: reporters.flatMap(Struct.get('reportPaths')),
        stdoutReporters: Array.match(silent, { onEmpty: () => [defaultReporter], onNonEmpty: Function.identity }),
        workers: config.workers,
        hasWebServer: allWebServers.length > 0,
        commands: allWebServers.flatMap(({ command, reuseExistingServer, env, wait }) => (reuseExistingServer === true && wait?.stdout === undefined && wait?.stderr === undefined && Record.isEmptyRecord(env ?? {}) ? Array.fromNullishOr(command) : [])),
        suites: Iterator.zip([projects, projectFiles])
            .map(([project, files]) => {
                const matchers = project.project.testMatch === undefined ? [] : Array.ensure(project.project.testMatch);
                const { workers = config.workers } = project.project;
                return {
                    ...Struct.pick(project.project, ['name', 'outputDir', 'testDir']),
                    default: project.default,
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

export { resolvePlaywrightConfig };
