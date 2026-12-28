import { realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, isAbsolute, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { getCallSites } from 'node:util';
import { escapeGlob } from '@nx/devkit';
import { ExecutorCommand } from '@rasm/nx/executor-command';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Number, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REPORT_FOLDERS: Record.ReadonlyRecord<string, string> = { html: 'playwright-report', blob: 'blob-report', perfetto: 'test-results' };
const OWN_MODULES = new Set([import.meta.url, import.meta.resolve('@rasm/nx/evaluate')].map((url) => fileURLToPath(url)));
const LAUNCHERS = [[], ['npx'], ['yarn'], ['bun'], ['bunx'], ['bun', 'x'], ['pnpm'], ['pnpm', 'exec'], ['pnpx']];

// --- [TYPES] ---------------------------------------------------------------------------

const Server = Schema.Struct({
    ...Struct.Record(['command', 'cwd'], Schema.optional(Schema.String)),
    reuseExistingServer: Schema.optional(Schema.Boolean),
    env: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
    wait: Schema.optional(Schema.Struct(Struct.Record(['stdout', 'stderr'], Schema.optional(Schema.Unknown)))),
});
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
            filterProjects: Schema.declare((input: unknown): input is (projects: readonly (typeof Project.Type)[], names?: readonly string[]) => readonly (typeof Project.Type)[] => Predicate.isFunction(input)),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const task = (words: Array.NonEmptyReadonlyArray<string>) => {
    const [cli, verb = '', name = ''] = words.slice(-3);
    const pair = verb === 'run' ? name.split(':') : [name, verb];
    const valid = cli === 'nx' && Array.contains(LAUNCHERS, words.slice(0, -3)) && pair.every((part) => part !== '' && !part.startsWith('-') && !/[\s:\|]/v.test(part) && escapeGlob(part) === part);
    return valid && Predicate.isTupleOf(pair, 2) ? Option.some({ project: pair[0], target: pair[1] }) : Option.none();
};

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
    const relativize = (path: string) => NxWorkspace.relativize(root, path);
    const output = variables['PLAYWRIGHT_OUTPUT_DIR'];
    const reporters = config.reporter.map(([name, options]) => {
        const decoded = Option.getOrUndefined(decodeReporter(options));
        const outputDir = decoded?.outputDir ?? decoded?.outputFolder;
        const preset = Record.get(REPORT_FOLDERS, name);
        const routed = output !== undefined && Option.isSome(preset);
        const folder = Option.map(Option.firstSomeOf([preset, Option.fromUndefinedOr(outputDir)]), (fallback) => resolveReporterOutputPath(fallback, configDir, outputDir));
        return { name, routed, reportPaths: Option.toArray(Option.firstSomeOf([Option.map(Option.fromUndefinedOr(decoded?.outputFile), (outputFile) => resolve(configDir, outputFile)), routed ? Option.none() : folder])) };
    });
    const silent = Array.dedupe(reporters.flatMap(({ name, routed, reportPaths }) => (routed || reportPaths.length > 0 ? [] : [name])));
    const routes = reporters.flatMap(({ name, routed }) => (routed ? [name] : []));
    const reports = reporters.flatMap(Struct.get('reportPaths'));
    const folders = output === undefined ? [] : ['test-results', ...routes].map((leaf) => resolve(output, leaf));
    const isOutsideOutput = (path: string) => folders.every((folder) => !NxWorkspace.isContained(relative(folder, path)));
    const select = (names?: readonly string[]) => projectUtils.buildProjectsClosure(names?.length === 0 ? [] : projectUtils.filterProjects(projects, names));
    const defaults = output === undefined ? select() : undefined;
    const fsCache = new Map<string, unknown>();
    const suites = yield* Effect.forEach(
        projects.filter((project) => defaults === undefined || defaults.has(project)),
        Effect.fnUntraced(function* (project) {
            const files = yield* Effect.tryPromise({ try: () => projectUtils.collectFilesForProject(project, fsCache), catch: (cause) => new Cause.UnknownError(cause, `failed to collect test files for project ${project.project.name}`) });
            return { project, files: files.map(relativize).filter(NxWorkspace.isContained) };
        }),
    );
    const matched = suites.filter(({ files }) => files.length > 0);
    const packProjects = matched.flatMap(
        ({
            project: {
                project: { name, outputDir },
            },
        }) => (output !== undefined && NxWorkspace.isContained(relative(output, outputDir)) && isOutsideOutput(outputDir) ? [name] : []),
    );
    const pack = select(packProjects);
    const testProjects = pack.size === 0 ? undefined : matched.flatMap(({ project }) => (project.default && !pack.has(project) ? [project.project.name] : []));
    const test = defaults ?? select(testProjects);
    const parser = yield* Effect.cached(ExecutorCommand.parse);
    const servers = Effect.forEach(({ command, cwd = '.', reuseExistingServer, env, wait }: typeof Server.Type) => {
        const reusable = reuseExistingServer === true && wait?.stdout === undefined && wait?.stderr === undefined && Record.isEmptyRecord(env ?? {});
        const local = NxWorkspace.isWorkspacePath(relative(root, resolve(configDir, cwd)));
        return reusable && local && command !== undefined && command !== '' ? Effect.map(parser, (parse) => Option.getOrElse(Option.flatMap(parse(command), task), () => (/(?:^|\s)["']?nx(?:@\S+)?["']?(?:\s|$)/v.test(command) ? command : null))) : Effect.succeed(null);
    });
    return {
        loaded: [...globalSetups, ...globalTeardowns],
        environment: [...environment, ...(silent.length === 0 ? ['CI'] : [])],
        routes,
        folders: folders.map(relativize),
        reports: reports.filter(isOutsideOutput).map(relativize),
        stdoutReporters: routes.length + reports.length === 0 ? [] : Array.match(silent, { onEmpty: () => [defaultReporter], onNonEmpty: Function.identity }),
        workers: config.workers,
        testProjects: testProjects ?? [],
        packProjects,
        servers: yield* servers(test.size + pack.size === 0 ? [] : webServers),
        suites: yield* Effect.forEach(
            suites,
            Effect.fnUntraced(function* ({ project, files }) {
                const matchers = project.project.testMatch === undefined ? [] : Array.ensure(project.project.testMatch);
                const { workers = config.workers, outputDir, testDir, webServer } = project.project;
                return {
                    outputDir: relativize(outputDir),
                    testDir: relativize(testDir),
                    test: test.has(project),
                    pack: pack.has(project),
                    servers: yield* servers(test.has(project) || pack.has(project) ? webServer : []),
                    files,
                    workers: project.fullyParallel === true ? workers : Number.min(workers, files.length),
                    patterns: matchers.length > 0 && matchers.every(Predicate.isString) ? matchers.map((pattern) => (pattern.startsWith('**/') ? pattern : posix.join('**', pattern))) : ['**/*'],
                };
            }),
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolvePlaywrightConfig };
