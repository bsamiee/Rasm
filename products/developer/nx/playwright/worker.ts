import { createRequire } from 'node:module';
import { isAbsolute, resolve, sep } from 'node:path';
import process from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { getCallSites } from 'node:util';
import { parentPort, workerData } from 'node:worker_threads';
import { recorded } from '@rasm/nx/worker';
import { Array, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROUTED: ReadonlySet<string> = new Set(['html', 'blob', 'perfetto']);
const REPORTS: Readonly<Record<string, string>> = { html: 'playwright-report', blob: 'blob-report', perfetto: 'test-results' };

// --- [MODELS] --------------------------------------------------------------------------

const Task = Schema.Tuple([Schema.String, Schema.Boolean]).annotate({ description: 'The absolute path of a Playwright config and whether its run routes under outputPath the built-in reporters whose default file name lets PLAYWRIGHT_<NAME>_OUTPUT_DIR alone place their files, which json and junit lack' });
const Server = Schema.Struct({
    command: Schema.optional(Schema.String),
    reuseExistingServer: Schema.optional(Schema.Boolean),
    env: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
    wait: Schema.optional(Schema.Struct({ stdout: Schema.optional(Schema.Unknown), stderr: Schema.optional(Schema.Unknown) })),
}).annotate({ description: 'A webServer row: the command Playwright starts, whether it reuses a server already listening, and the env and output wait that bind it to the process Playwright starts' });
const Project = Schema.Struct({ default: Schema.Boolean, project: Schema.Struct({ name: Schema.String, outputDir: Schema.String, testDir: Schema.String, webServer: Schema.Array(Server) }) }).pipe(Schema.is, Schema.declare);
const Full = Schema.Struct({
    configDir: Schema.String,
    globalSetups: Schema.Array(Schema.String),
    globalTeardowns: Schema.Array(Schema.String),
    webServers: Schema.Array(Server),
    config: Schema.Struct({ reporter: Schema.Array(Schema.Tuple([Schema.String, Schema.optionalKey(Schema.Unknown)])) }),
    projects: Schema.Array(Project),
}).annotate({
    description:
        'The FullConfigInternal loadConfigFromFile returns: config folder, global setup and teardown scripts, webServer rows, resolved reporters, and each FullProjectInternal row kept whole for collectFilesForProject and buildProjectsClosure, holding whether a run without --project selects it and the name, output folder, test folder, and webServer rows of its project',
});
const Loader = Schema.Struct({
    configLoader: Schema.Struct({ loadConfigFromFile: Schema.declare((input: unknown): input is (file: string) => Promise<unknown> => Predicate.isFunction(input)) }),
    resolveReporterOutputPath: Schema.declare((input: unknown): input is (defaultValue: string, configDir: string, configValue: string | undefined) => string => Predicate.isFunction(input)),
    projectUtils: Schema.Struct({
        collectFilesForProject: Schema.declare((input: unknown): input is (project: typeof Project.Type, fsCache: Map<string, unknown>) => Promise<readonly string[]> => Predicate.isFunction(input)),
        buildProjectsClosure: Schema.declare((input: unknown): input is (projects: readonly (typeof Project.Type)[]) => ReadonlyMap<typeof Project.Type, unknown> => Predicate.isFunction(input)),
    }),
}).annotate({
    description:
        'The configLoader member of playwright/lib/common, the loader playwright test resolves its configuration with, the resolveReporterOutputPath member of playwright/lib/util, which resolves the folder a reporter states against the config folder and places the default folder of a built-in reporter beside the package.json nearest the config, and the projectUtils member of playwright/lib/runner, whose collectFilesForProject lists the test files a project runs through its testDir, testMatch, and testIgnore, walking each testDir once across the projects sharing its fsCache, and whose buildProjectsClosure lists the projects a run of given projects reaches through their dependencies and teardown',
});
const Reported = Schema.Struct({ outputFile: Schema.optionalKey(Schema.String), outputDir: Schema.optionalKey(Schema.String), outputFolder: Schema.optionalKey(Schema.String) }).annotate({
    description: 'The file and folder options of a resolved [reporter, options] Playwright entry',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (entry: string, routed: boolean) {
    const playwright = createRequire(createRequire(entry).resolve('@playwright/test'));
    const modules = yield* Effect.forEach(['playwright/lib/common', 'playwright/lib/util', 'playwright/lib/runner'], (at) => Effect.promise((): Promise<unknown> => import(pathToFileURL(playwright.resolve(at)).href)));
    const { configLoader, resolveReporterOutputPath, projectUtils } = yield* Schema.decodeUnknownEffect(Loader)(Object.assign({}, ...modules));
    const environment = new Set<string | symbol>();
    const noted = (key: string | symbol) => {
        const script = getCallSites().find(({ scriptName }) => scriptName !== import.meta.url)?.scriptName ?? '';
        const caller = URL.canParse(script) && script.startsWith('file:') ? fileURLToPath(script) : script;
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
        Effect.zipWith(
            recorded,
            Effect.promise(() => configLoader.loadConfigFromFile(entry)),
            (held, loaded) => [held, loaded] as const,
        ),
    );
    const { configDir, globalSetups, globalTeardowns, webServers, config, projects } = yield* Schema.decodeUnknownEffect(Full)(full);
    const walked = new Map<string, unknown>();
    const found = yield* Effect.forEach(projects, (project) => Effect.promise(() => projectUtils.collectFilesForProject(project, walked)));
    const reports = config.reporter.map(([name, options]) => {
        const { outputFile, outputFolder, outputDir = outputFolder } = Option.getOrElse(Schema.decodeUnknownOption(Reported)(options), () => Reported.make({}));
        const routes = routed && ROUTED.has(name);
        const folder = Option.map(Option.firstSomeOf([Record.get(REPORTS, name), Option.fromUndefinedOr(outputDir)]), (fallback) => resolveReporterOutputPath(fallback, configDir, outputDir));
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
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

parentPort?.postMessage(await Effect.runPromise(Effect.flatMap(Schema.decodeUnknownEffect(Task)(workerData), ([entry, routed]) => read(entry, routed))));
