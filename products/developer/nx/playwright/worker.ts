import { createRequire } from 'node:module';
import { isAbsolute, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { getCallSites } from 'node:util';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPORTS: Record.ReadonlyRecord<string, string> = { html: 'playwright-report', blob: 'blob-report', perfetto: 'test-results' };

// --- [MODELS] --------------------------------------------------------------------------

const Server = Schema.Struct({
    command: Schema.optional(Schema.String),
    reuseExistingServer: Schema.optional(Schema.Boolean),
    env: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
    wait: Schema.optional(Schema.Struct({ stdout: Schema.optional(Schema.Unknown), stderr: Schema.optional(Schema.Unknown) })),
});

class Project extends Schema.Opaque<Project>()(
    Schema.Struct({
        default: Schema.Boolean,
        project: Schema.Struct({
            name: Schema.String,
            outputDir: Schema.String,
            testDir: Schema.String,
            webServer: Schema.Array(Server),
        }),
    }).pipe(Schema.is, Schema.declare),
) {}

class Full extends Schema.Opaque<Full>()(
    Schema.Struct({
        configDir: Schema.String,
        globalSetups: Schema.Array(Schema.String),
        globalTeardowns: Schema.Array(Schema.String),
        webServers: Schema.Array(Server),
        config: Schema.Struct({ reporter: Schema.Array(Schema.Tuple([Schema.String, Schema.optionalKey(Schema.Unknown)])) }),
        projects: Schema.Array(Project),
    }),
) {}

class Loader extends Schema.Opaque<Loader>()(
    Schema.Struct({
        configLoader: Schema.Struct({
            loadConfigFromFile: Schema.declare((input: unknown): input is (file: string) => Promise<unknown> => Predicate.isFunction(input)),
        }),
        resolveReporterOutputPath: Schema.declare((input: unknown): input is (defaultValue: string, configDir: string, configValue: string | undefined) => string => Predicate.isFunction(input)),
        projectUtils: Schema.Struct({
            collectFilesForProject: Schema.declare((input: unknown): input is (project: Project, fsCache: Map<string, unknown>) => Promise<readonly string[]> => Predicate.isFunction(input)),
            buildProjectsClosure: Schema.declare((input: unknown): input is (projects: readonly Project[]) => ReadonlyMap<Project, unknown> => Predicate.isFunction(input)),
        }),
    }),
) {}

const ReporterOptions = Schema.Struct({
    outputFile: Schema.optionalKey(Schema.String),
    outputDir: Schema.optionalKey(Schema.String),
    outputFolder: Schema.optionalKey(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const toFilePath = UndefinedOr.liftThrowable(fileURLToPath);

const isUserCaller = () => {
    const script = getCallSites().find(({ scriptName }) => scriptName !== '' && scriptName !== import.meta.url && !scriptName.startsWith('node:'))?.scriptName ?? '';
    const caller = toFilePath(script) ?? script;
    return isAbsolute(caller) && !caller.split(/[/\\]/u).includes('node_modules');
};

const summarizeReports = (reporters: Full['config']['reporter'], configDir: string, outputPath: string | undefined, resolveReporterOutputPath: Loader['resolveReporterOutputPath']) =>
    reporters.map(([name, options]) => {
        const { outputFile, outputFolder, outputDir = outputFolder } = Option.getOrElse(Schema.decodeUnknownOption(ReporterOptions)(options), () => ReporterOptions.make({}));
        const preset = Record.get(REPORTS, name);
        const routes = outputPath !== undefined && Option.isSome(preset);
        const folder = Option.map(Option.firstSomeOf([preset, Option.fromUndefinedOr(outputDir)]), (fallback) => resolveReporterOutputPath(fallback, configDir, outputDir));
        return {
            name,
            routes,
            written: Option.toArray(Option.firstSomeOf([Option.map(Option.fromUndefinedOr(outputFile), (at) => resolve(configDir, at)), routes ? Option.none() : folder])),
        };
    });

const summarizeSuites = (projects: readonly Project[], found: readonly (readonly string[])[], buildProjectsClosure: Loader['projectUtils']['buildProjectsClosure']) =>
    Iterator.zip([projects, found])
        .map(([project, files]) => ({
            ...Struct.pick(project.project, ['name', 'outputDir', 'testDir']),
            default: project.default,
            closure: buildProjectsClosure([project])
                .keys()
                .map(({ project: { name } }) => name)
                .toArray(),
            files: [...files],
        }))
        .toArray();

const recordUserEnv = (environment: Set<string | symbol>, keys: readonly (string | symbol)[]) => {
    (isUserCaller() ? keys : []).forEach((key) => {
        environment.add(key);
    });
};

const createEnvProxy = (originalEnv: NodeJS.ProcessEnv, environment: Set<string | symbol>): NodeJS.ProcessEnv => {
    const trackRead = (key: string | symbol) => {
        recordUserEnv(environment, [key]);
        return key;
    };
    return new Proxy(originalEnv, {
        get: (held, key): unknown => Reflect.get(held, trackRead(key)),
        has: (held, key) => Reflect.has(held, trackRead(key)),
        getOwnPropertyDescriptor: (held, key) => Reflect.getOwnPropertyDescriptor(held, trackRead(key)),
        ownKeys: (held) => {
            const keys = Reflect.ownKeys(held);
            recordUserEnv(environment, keys);
            return keys;
        },
        set: (held, key, value) => Reflect.set(held, key, value),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Effect.fnUntraced(function* ({ entry, outputPath }: { readonly entry: string; readonly outputPath?: string }) {
    const pwEntry = yield* Effect.try({
        try: () => createRequire(entry).resolve('@playwright/test'),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} resolves no @playwright/test package`),
    });
    const pwRequire: (specifier: string) => unknown = createRequire(pwEntry);
    const modules = yield* Effect.try({
        try: (): readonly unknown[] => ['playwright/lib/common', 'playwright/lib/util', 'playwright/lib/runner'].map((specifier) => pwRequire(specifier)),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} could not load Playwright internal modules`),
    });
    const { configLoader, resolveReporterOutputPath, projectUtils } = yield* Schema.decodeUnknownEffect(Loader)(Object.assign({}, ...modules));
    const environment = new Set<string | symbol>();
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            const originalEnv = process.env;
            Reflect.deleteProperty(process, '__pw_initiator__');
            Object.assign(process, { env: createEnvProxy(originalEnv, environment) });
            return originalEnv;
        }),
        (originalEnv) =>
            Effect.sync(() => {
                Reflect.deleteProperty(process, '__pw_initiator__');
                Object.assign(process, { env: originalEnv });
            }),
    );
    const full = yield* Effect.tryPromise({
        try: () => configLoader.loadConfigFromFile(entry),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} could not be loaded as a Playwright config`),
    });
    const { configDir, globalSetups, globalTeardowns, webServers, config, projects } = yield* Schema.decodeUnknownEffect(Full)(full);
    const walked = new Map<string, unknown>();
    const found = yield* Effect.forEach(projects, (project) =>
        Effect.tryPromise({
            try: () => projectUtils.collectFilesForProject(project, walked),
            catch: (cause) => new Cause.UnknownError(cause, `${entry}: failed to collect test files for project ${project.project.name}`),
        }),
    );
    const reports = summarizeReports(config.reporter, configDir, outputPath, resolveReporterOutputPath);
    const allWebServers = [...webServers, ...projects.flatMap(({ project }) => project.webServer)];
    return {
        environment: Array.dedupe([...environment].filter(Predicate.isString)),
        scripts: Array.dedupe([...globalSetups, ...globalTeardowns]),
        routes: Array.dedupe(reports.filter(({ routes }) => routes).map(({ name }) => name)),
        reported: Array.dedupe(reports.flatMap(({ written }) => written)),
        hasWebServer: allWebServers.length > 0,
        commands: allWebServers.flatMap(({ command, reuseExistingServer, env, wait }) => (reuseExistingServer === true && wait?.stdout === undefined && wait?.stderr === undefined && Record.isEmptyRecord(env ?? {}) ? Array.fromNullishOr(command) : [])),
        suites: summarizeSuites(projects, found, projectUtils.buildProjectsClosure),
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
