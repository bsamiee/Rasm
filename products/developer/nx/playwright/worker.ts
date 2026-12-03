import { createRequire } from 'node:module';
import { isAbsolute, resolve, sep } from 'node:path';
import process from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { getCallSites } from 'node:util';
import { parentPort, workerData } from 'node:worker_threads';
import { recorded } from '@rasm/nx/worker';
import { Array, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { Loaded } from '#/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPORTS: Readonly<Record<string, string>> = { html: 'playwright-report', blob: 'blob-report', perfetto: 'test-results' };

// --- [MODELS] --------------------------------------------------------------------------

const Task = Schema.Tuple([Schema.String, Schema.Boolean]);
type Task = typeof Task.Encoded;
const Server = Schema.Struct({
    command: Schema.optional(Schema.String),
    reuseExistingServer: Schema.optional(Schema.Boolean),
    env: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
    wait: Schema.optional(Schema.Struct({ stdout: Schema.optional(Schema.Unknown), stderr: Schema.optional(Schema.Unknown) })),
});
const Project = Schema.Struct({ default: Schema.Boolean, project: Schema.Struct({ name: Schema.String, outputDir: Schema.String, testDir: Schema.String, webServer: Schema.Array(Server) }) }).pipe(Schema.is, Schema.declare);
const Full = Schema.Struct({
    configDir: Schema.String,
    globalSetups: Schema.Array(Schema.String),
    globalTeardowns: Schema.Array(Schema.String),
    webServers: Schema.Array(Server),
    config: Schema.Struct({ reporter: Schema.Array(Schema.Tuple([Schema.String, Schema.optionalKey(Schema.Unknown)])) }),
    projects: Schema.Array(Project),
});
const Loader = Schema.Struct({
    configLoader: Schema.Struct({ loadConfigFromFile: Schema.declare((input: unknown): input is (file: string) => Promise<unknown> => Predicate.isFunction(input)) }),
    resolveReporterOutputPath: Schema.declare((input: unknown): input is (defaultValue: string, configDir: string, configValue: string | undefined) => string => Predicate.isFunction(input)),
    projectUtils: Schema.Struct({
        collectFilesForProject: Schema.declare((input: unknown): input is (project: typeof Project.Type, fsCache: Map<string, unknown>) => Promise<readonly string[]> => Predicate.isFunction(input)),
        buildProjectsClosure: Schema.declare((input: unknown): input is (projects: readonly (typeof Project.Type)[]) => ReadonlyMap<typeof Project.Type, unknown> => Predicate.isFunction(input)),
    }),
});
const Reported = Schema.Struct({ outputFile: Schema.optionalKey(Schema.String), outputDir: Schema.optionalKey(Schema.String), outputFolder: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (entry: string, routed: boolean) {
    const playwright = createRequire(createRequire(entry).resolve('@playwright/test'));
    const modules = yield* Effect.forEach(['playwright/lib/common', 'playwright/lib/util', 'playwright/lib/runner'], (at) => Effect.promise((): Promise<unknown> => import(pathToFileURL(playwright.resolve(at)).href)));
    const { configLoader, resolveReporterOutputPath, projectUtils } = yield* Schema.decodeUnknownEffect(Loader)(Object.assign({}, ...modules));
    const environment = new Set<string | symbol>();
    const noted = (key: string | symbol) => {
        const script = getCallSites().find(({ scriptName }) => scriptName !== import.meta.url)?.scriptName ?? '';
        const caller = Option.getOrElse(Option.liftThrowable(fileURLToPath)(script), () => script);
        if (isAbsolute(caller) && !caller.split(sep).includes('node_modules')) {
            environment.add(key);
        }
        return key;
    };
    yield* Effect.sync(() => {
        process.env = new Proxy(process.env, {
            get: (held, key): unknown => Reflect.get(held, noted(key)),
            has: (held, key) => Reflect.has(held, noted(key)),
            getOwnPropertyDescriptor: (held, key) => Reflect.getOwnPropertyDescriptor(held, noted(key)),
            ownKeys: (held) => Reflect.ownKeys(held).map(noted),
            set: (held, key, value) => Reflect.set(held, key, value),
        });
    });
    const [edges, full] = yield* Effect.scoped(
        Effect.zip(
            recorded,
            Effect.promise(() => configLoader.loadConfigFromFile(entry)),
        ),
    );
    const { configDir, globalSetups, globalTeardowns, webServers, config, projects } = yield* Schema.decodeUnknownEffect(Full)(full);
    const walked = new Map<string, unknown>();
    const found = yield* Effect.forEach(projects, (project) => Effect.promise(() => projectUtils.collectFilesForProject(project, walked)));
    const reports = config.reporter.map(([name, options]) => {
        const { outputFile, outputFolder, outputDir = outputFolder } = Option.getOrElse(Schema.decodeUnknownOption(Reported)(options), () => Reported.make({}));
        const preset = Record.get(REPORTS, name);
        const routes = routed && Option.isSome(preset);
        const folder = Option.map(Option.firstSomeOf([preset, Option.fromUndefinedOr(outputDir)]), (fallback) => resolveReporterOutputPath(fallback, configDir, outputDir));
        return { name, routes, written: Option.toArray(Option.firstSomeOf([Option.map(Option.fromUndefinedOr(outputFile), (at) => resolve(configDir, at)), routes ? Option.none() : folder])) };
    });
    return {
        edges,
        environment: [...environment].filter(Predicate.isString),
        scripts: [...globalSetups, ...globalTeardowns],
        routes: reports.filter(({ routes }) => routes).map(({ name }) => name),
        reported: reports.flatMap(({ written }) => written),
        commands: [...webServers, ...projects.flatMap(({ project }) => project.webServer)].flatMap(({ command, reuseExistingServer, env, wait }) => (reuseExistingServer === true && wait?.stdout === undefined && wait?.stderr === undefined && Record.isEmptyRecord(env ?? {}) ? Array.fromNullishOr(command) : [])),
        suites: Array.zipWith(projects, found, (project, files) => ({
            ...Struct.pick(project.project, ['name', 'outputDir', 'testDir']),
            default: project.default,
            closure: projectUtils
                .buildProjectsClosure([project])
                .keys()
                .map(({ project: { name } }) => name)
                .toArray(),
            found: Array.isReadonlyArrayNonEmpty(files),
        })),
    } satisfies Loaded;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

parentPort?.postMessage(await Effect.runPromise(Effect.flatMap(Schema.decodeUnknownEffect(Task)(workerData), ([entry, routed]) => read(entry, routed))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Task };
