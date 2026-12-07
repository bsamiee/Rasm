import { execFileSync, type SpawnSyncOptions, type SpawnSyncOptionsWithBufferEncoding } from 'node:child_process';
import { once } from 'node:events';
import { mkdirSync, mkdtempDisposableSync, readdirSync, realpathSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import { createServer, type RequestListener } from 'node:http';
import { url } from 'node:inspector';
import { devNull, tmpdir } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, relative } from 'node:path';
import { chdir, cwd, env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { type ExecutorContext, type NxJsonConfiguration, type NxPlugin, type ProjectGraph, readJsonFile, readProjectsConfigurationFromProjectGraph, readTargetOptions, type TaskGraph, type Tree } from '@nx/devkit';
import { Array, Cause, DateTime, Duration, Effect, Option, Predicate, Record, Schema } from 'effect';
import type { VersionActions } from 'nx/release';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { getLastValueFromAsyncIterableIterator, LoadedNxPlugin, retrieveProjectConfigurations } from 'nx/src/devkit-internals';
import { runCommands } from 'nx/src/executors/run-commands/run-commands.impl';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { HashPlanInspector } from 'nx/src/hasher/hash-plan-inspector';
import { getFilesForOutputsBatch, ReadinessProbe } from 'nx/src/native';
import { createNodes as packageJsonNodes, name as packageJsonName } from 'nx/src/plugins/package-json';
import { ProjectJsonProjectsPlugin } from 'nx/src/plugins/project-json/build-nodes/project-json';
import { buildProjectGraphUsingProjectFileMap } from 'nx/src/project-graph/build-project-graph';
import type { FileMapCache } from 'nx/src/project-graph/nx-deps-cache';
import { retrieveWorkspaceFiles } from 'nx/src/project-graph/utils/retrieve-workspace-files';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getReadyWhen } from 'nx/src/tasks-runner/readiness/ready-when';
import { resetWorkspaceContext } from 'nx/src/utils/workspace-context';
import { setWorkspaceRoot, workspaceRoot } from 'nx/src/utils/workspace-root';
import { expect, onTestFinished, type RunnerTestCase, TestRunner, test, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Spawned<O> = readonly [file: string, args: readonly string[], options: O];

// --- [CONSTANTS] -----------------------------------------------------------------------

const typescript = ['typescript', import.meta.resolve('@typescript/native/package.json')] as const;
const REPORTING = Duration.seconds(5);
const FILE_HOOK_TIMEOUT = Duration.toMillis(Duration.minutes(15));
const TEMP_ROOT = realpathSync(tmpdir());
const DEFAULT_PLUGINS = [new LoadedNxPlugin({ name: packageJsonName, createNodes: packageJsonNodes }, { plugin: packageJsonName }), new LoadedNxPlugin(ProjectJsonProjectsPlugin, { plugin: ProjectJsonProjectsPlugin.name })];

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.Struct({
    name: Schema.String,
    bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])),
});

const Listening = Schema.Struct({ port: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContained = (rel: string) => rel === '' || (!isAbsolute(rel) && rel !== '..' && !rel.startsWith('../') && !rel.startsWith('..\\'));

const environment = (root: string, set: Record.ReadonlyRecord<string, string> = {}) => {
    const inherited = Record.filter(env, (value, name): value is string => Predicate.isString(value) && !['NX_', 'VITEST', 'npm_'].some((prefix) => name.startsWith(prefix)) && !['NODE_ENV', 'NO_COLOR', 'VIRTUAL_ENV', 'GITHUB_ACTIONS'].includes(name));
    return {
        ...inherited,
        NX_DAEMON: 'false',
        NX_TUI: 'false',
        NX_WORKSPACE_DATA_DIRECTORY: join(root, '.nx', 'workspace-data'),
        NUGET_PACKAGES: join(import.meta.dirname, '../../../.cache/nuget/packages'),
        FORCE_COLOR: '0',
        PATH: [join(root, 'node_modules/.bin'), ...Option.toArray(Record.get(inherited, 'PATH'))].join(delimiter),
        ...set,
    };
};

function limitToTest(file: string, args: readonly string[]): Spawned<SpawnSyncOptionsWithBufferEncoding>;
function limitToTest<O extends SpawnSyncOptions>(file: string, args: readonly string[], options: O): Spawned<O>;
function limitToTest(file: string, args: readonly string[], options: SpawnSyncOptions = {}): Spawned<SpawnSyncOptions> {
    const current = TestRunner.getCurrentTest<RunnerTestCase | undefined>();
    const now = DateTime.toEpochMillis(DateTime.nowUnsafe());
    const left = current === undefined ? FILE_HOOK_TIMEOUT : Math.max(1, (current.result?.startTime ?? now) + current.timeout - now);
    return [file, file === execPath && url() === undefined ? [`--process-timeout=${Math.max(1, left - Duration.toMillis(REPORTING))}ms`, '--process-timeout-worker-stacks', ...args] : args, { ...options, timeout: left }];
}

const refusalCases = (tool: string) => {
    const command = Schema.String.check(Schema.isPattern(new RegExp(`^${RegExp.escape(tool)} `, 'u')));
    return [
        { case: 'a missing executable', scripts: {}, refusal: Schema.TaggedStruct('PlatformError', { reason: Schema.TaggedStruct('NotFound', { method: Schema.Literal('spawn'), pathOrDescriptor: command }) }) },
        { case: 'a non-zero exit', scripts: { [tool]: 'echo refused >&2\nexit 3' }, refusal: new RegExp(`^${RegExp.escape(tool)} .*exited 3: refused$`, 'u') },
    ];
};

const writeScripts = (folder: string, scripts: Record.ReadonlyRecord<string, string>, path: string) => {
    mkdirSync(folder, { recursive: true });
    Record.toEntries(scripts).forEach(([name, body]) => writeFileSync(join(folder, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 }));
    vi.stubEnv('PATH', path);
};

const replacePath = (folder: string, scripts: Record.ReadonlyRecord<string, string>) => writeScripts(folder, scripts, folder);

const prependPath = (folder: string, scripts: Record.ReadonlyRecord<string, string>) => writeScripts(folder, scripts, Array.dedupe([folder, ...(env['PATH']?.split(delimiter) ?? [])]).join(delimiter));

const buildGraph = Effect.fnUntraced(function* <T>(root: string, { createNodes, createDependencies }: Pick<NxPlugin<T>, 'createNodes' | 'createDependencies'>, options: T | undefined, files: FileMapCache | null) {
    resetWorkspaceContext();
    const specifiedPlugins =
        createNodes === undefined && createDependencies === undefined
            ? []
            : [
                  new LoadedNxPlugin(
                      {
                          name: 'plugin-under-test',
                          ...(createNodes === undefined ? {} : { createNodes: [createNodes[0], (matched, _, context) => createNodes[1](matched, options, context)] }),
                          ...(createDependencies === undefined ? {} : { createDependencies: (_, context) => createDependencies(options, context) }),
                      },
                      { plugin: 'plugin-under-test' },
                  ),
              ];
    const read = yield* Effect.promise(() => retrieveProjectConfigurations({ specifiedPlugins, defaultPlugins: DEFAULT_PLUGINS }, root, readNxJson(root)));
    const { fileMap, rustReferences } = yield* Effect.promise(() => retrieveWorkspaceFiles(root, read.projectRootMap));
    const result = yield* Effect.promise(() => buildProjectGraphUsingProjectFileMap(read.projects, read.externalNodes, fileMap, rustReferences, files, specifiedPlugins, read.sourceMaps));
    if (root !== workspaceRoot) {
        resetWorkspaceContext();
    }
    return result;
});

const taskGraph = (graph: ProjectGraph, projects: readonly string[], targets: readonly string[], configuration?: string, overrides: Record.ReadonlyRecord<string, unknown> = {}) => createTaskGraph(graph, {}, [...projects], [...targets], configuration, { ...overrides });

const findTask = (tasks: TaskGraph, project: string, target: string) =>
    Option.getOrThrowWith(
        Array.findFirst(Record.values(tasks.tasks), ({ target: at }) => at.project === project && at.target === target),
        () => new Cause.NoSuchElementError(`${project} has no task ${target} in the task graph`),
    );

const outputs = (graph: ProjectGraph, project: string, target: string, configuration?: string, overrides: Record.ReadonlyRecord<string, unknown> = {}) => findTask(taskGraph(graph, [project], [target], configuration, overrides), project, target).outputs;

const targetOptions = <S extends Schema.Constraint>(schema: S, graph: ProjectGraph, project: string, target: string, configuration?: string) =>
    Schema.decodeUnknownPromise(Schema.toEncoded(schema))(
        readTargetOptions({ project, target, ...(configuration === undefined ? {} : { configuration }) }, { root: workspaceRoot, cwd: workspaceRoot, isVerbose: false, projectGraph: graph, projectsConfigurations: readProjectsConfigurationFromProjectGraph(graph), nxJsonConfiguration: readNxJson(workspaceRoot) }),
    );

const versionActions = <A extends VersionActions>(Actions: new (...args: ConstructorParameters<typeof VersionActions>) => A, tree: Tree, graph: ProjectGraph, project: string, release?: NxJsonConfiguration['release']) =>
    Effect.gen(function* () {
        const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(graph, {}, release ?? { projects: [project], projectsRelationship: 'independent' }));
        const [node, [name, { docker: _docker, ...group }]] = yield* Effect.fromOption(Option.all([Record.get(graph.nodes, project), Record.findFirst(nxReleaseConfig?.groups ?? {}, ({ projects }) => projects.includes(project))]), () => new Cause.UnknownError(error, `${project} is no project of one release group`));
        const actions = new Actions({ ...group, name, resolvedVersionPlans: false }, node, { ...group.version, versionActionsOptions: node.data.release?.version?.versionActionsOptions ?? group.version.versionActionsOptions, manifestRootsToUpdate: [], dockerOptions: {} });
        yield* Effect.promise(() => actions.init(tree));
        return actions;
    }).pipe(Effect.runPromise);

const listen = (port = 0, listener?: RequestListener) => {
    const server = createServer(listener).listen(port, '127.0.0.1');
    const close = () => {
        const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
        server.closeAllConnections();
        return closed;
    };
    onTestFinished(close);
    return Effect.promise(() => once(server, 'listening')).pipe(
        Effect.flatMap(() => Schema.decodeUnknownEffect(Listening)(server.address())),
        Effect.map(({ port: bound }) => ({ port: bound, close })),
        Effect.runPromise,
    );
};

const taskTimes = (from: number, to: number): unknown => {
    const instant = Schema.Finite.check(Schema.isBetween({ minimum: from, maximum: to }));
    return expect.schemaMatching(Schema.toStandardSchemaV1(Schema.Struct({ startTime: instant, endTime: instant }).check(Schema.makeFilter(({ startTime, endTime }) => startTime <= endTime || `ends at ${endTime} before it starts at ${startTime}`))));
};

const inputPaths = (inputs: readonly unknown[]): readonly string[] =>
    inputs.flatMap((input) => {
        if (Predicate.isString(input)) {
            return [input];
        }
        if (Predicate.hasProperty(input, 'fileset') && Predicate.isString(input.fileset)) {
            return [input.fileset];
        }
        if (Predicate.hasProperty(input, 'json') && Predicate.isString(input.json)) {
            return [input.json];
        }
        return [];
    });

const optionCwds = (options: unknown, field: string) => {
    const direct = Predicate.hasProperty(options, 'cwd') && Predicate.isString(options.cwd) ? [{ field: `${field}.cwd`, path: options.cwd }] : [];
    const nested = ['commands', 'cacheCommands'].flatMap((key) =>
        Predicate.hasProperty(options, key) && globalThis.Array.isArray(options[key]) ? options[key].flatMap((entry: unknown, index: number) => (Predicate.hasProperty(entry, 'cwd') && Predicate.isString(entry.cwd) ? [{ field: `${field}.${key}.${index}.cwd`, path: entry.cwd }] : [])) : [],
    );
    return [...direct, ...nested];
};

const isUnportablePath = (path: string) => {
    const bare = path.startsWith('!') ? path.slice(1) : path;
    return bare.includes('\\') || bare.startsWith('/') || /^[A-Za-z]:/u.test(bare);
};

const targetPaths = (project: string, target: string, { inputs = [], outputs: declared = [], options, configurations = {} }: NonNullable<ProjectGraph['nodes'][string]['data']['targets']>[string]) => [
    ...inputPaths(inputs).map((path) => ({ project, field: `${target}.inputs`, path })),
    ...declared.map((path) => ({ project, field: `${target}.outputs`, path })),
    ...optionCwds(options, `${target}.options`).map((entry) => ({ project, ...entry })),
    ...Record.collect(configurations, (config, configOptions) => optionCwds(configOptions, `${target}.configurations.${config}`))
        .flat()
        .map((entry) => ({ project, ...entry })),
];

const unportable = (graph: ProjectGraph) => {
    const stated = Record.values(graph.nodes).flatMap(({ name, data: { root, namedInputs = {}, targets = {} } }) => [
        { project: name, field: 'root', path: root },
        ...Record.collect(namedInputs, (group, entries) => inputPaths(entries).map((path) => ({ project: name, field: `namedInputs.${group}`, path }))).flat(),
        ...Record.collect(targets, (target, config) => targetPaths(name, target, config)).flat(),
    ]);
    return stated.filter(({ path }) => isUnportablePath(path));
};

// --- [SERVICES] ------------------------------------------------------------------------

class Workspace {
    readonly #temp = mkdtempDisposableSync(join(TEMP_ROOT, 'nx-workspace-'));
    readonly root = realpathSync(this.#temp.path);

    static readonly scoped = Effect.acquireDisposable(Effect.sync(() => enterWorkspace())).pipe(Effect.map(({ workspace }) => workspace));

    [Symbol.dispose]() {
        this.#temp[Symbol.dispose]();
    }

    // --- [FILES]

    write(files: Readonly<Record<string, string>>) {
        Record.toEntries(files).forEach(([path, content]) => {
            mkdirSync(dirname(join(this.root, path)), { recursive: true });
            writeFileSync(join(this.root, path), content);
        });
        return this;
    }
    remove(...paths: readonly string[]) {
        paths.forEach((path) => unlinkSync(join(this.root, path)));
        return this;
    }
    install(...manifests: readonly (string | readonly [name: string, manifest: string])[]) {
        const [modules, bins] = [join(this.root, 'node_modules'), join(this.root, 'node_modules/.bin')];
        mkdirSync(bins, { recursive: true });
        manifests.forEach((entry) => {
            const [named, manifest] = Predicate.isString(entry) ? [undefined, fileURLToPath(entry)] : [entry[0], fileURLToPath(entry[1])];
            const { name: published, bin = {} } = Effect.runSync(Schema.decodeUnknownEffect(Manifest)(readJsonFile(manifest)));
            const at = join(modules, named ?? published);
            mkdirSync(dirname(at), { recursive: true });
            symlinkSync(dirname(manifest), at, 'dir');
            Record.toEntries(Predicate.isString(bin) ? { [basename(published)]: bin } : bin).forEach(([command, path]) => symlinkSync(relative(bins, join(at, path)), join(bins, command)));
        });
        return this;
    }
    files(...ignored: readonly string[]) {
        return new Set(
            readdirSync(this.root, { recursive: true, withFileTypes: true })
                .filter((entry) => entry.isFile())
                .map((entry) => relative(this.root, join(entry.parentPath, entry.name)))
                .filter((file) => !ignored.some((folder) => isContained(relative(folder, file)))),
        );
    }
    committed(...tags: readonly string[]) {
        const git = (...args: readonly string[]) => execFileSync(...this.spawned('git', args, {}, { GIT_CONFIG_GLOBAL: devNull, GIT_CONFIG_NOSYSTEM: '1', GIT_AUTHOR_NAME: 'Suite', GIT_AUTHOR_EMAIL: 'suite@example.com', GIT_COMMITTER_NAME: 'Suite', GIT_COMMITTER_EMAIL: 'suite@example.com' }));
        git('init', '--quiet', '--initial-branch=main');
        git('add', '.');
        git('commit', '--quiet', '--message', 'base');
        tags.forEach((tag) => {
            git('tag', '--annotate', tag, '--message', tag);
        });
        return git;
    }

    // --- [GRAPH]

    graph<T>(plugin: Pick<NxPlugin<T>, 'createNodes' | 'createDependencies'>, options?: T): Promise<ProjectGraph> {
        return this.built(plugin, options).then(({ projectGraph }) => projectGraph);
    }
    built<T>(plugin: Pick<NxPlugin<T>, 'createNodes' | 'createDependencies'>, options?: T, files: FileMapCache | null = null) {
        return Effect.runPromise(buildGraph(this.root, plugin, options, files));
    }
    cached(graph: ProjectGraph, project: string, target: string, configuration?: string) {
        return new Set(getFilesForOutputsBatch(this.root, [outputs(graph, project, target, configuration)]).flat());
    }
    ready(graph: ProjectGraph, project: string, target: string, overrides: Record.ReadonlyRecord<string, unknown> = {}) {
        return getReadyWhen(findTask(taskGraph(graph, [project], [target], undefined, overrides), project, target), graph, readProjectsConfigurationFromProjectGraph(graph).projects, this.root, env);
    }
    poll(graph: ProjectGraph, project: string, target: string, overrides: Record.ReadonlyRecord<string, unknown> = {}) {
        const probe = Option.filter(Option.fromNullishOr(this.ready(graph, project, target, overrides)), ({ kind }) => kind !== 'signal' && kind !== 'logMatches');
        return (within: Duration.Input) =>
            Effect.fromOption(probe, () => new Cause.NoSuchElementError(`${project}:${target} states no url, port, or command readiness probe`)).pipe(
                Effect.flatMap((stated) => Effect.promise(() => new ReadinessProbe({ ...stated, timeout: Duration.toMillis(within) }, this.root).wait())),
                Effect.runPromise,
            );
    }

    // --- [HASHING]

    hashed(graph: ProjectGraph, project: string, target: string, configuration?: string, variables: NodeJS.ProcessEnv = env) {
        const tasks = taskGraph(graph, [project], [target], configuration);
        return Effect.promise(() => createTaskHasher(graph, readNxJson(this.root)).hashTask(findTask(tasks, project, target), tasks, variables)).pipe(
            Effect.map(({ value }) => value),
            Effect.runPromise,
        );
    }
    planned(graph: ProjectGraph, project: string, target: string, excluded = false) {
        const inspector = new HashPlanInspector(graph, this.root);
        const { id } = findTask(taskGraph(graph, [project], [target]), project, target);
        return Effect.promise(() => inspector.init()).pipe(
            Effect.flatMap(() => Effect.fromOption(Record.get(inspector.inspectTaskInputs({ project, target }, {}, {}, excluded), id), () => new Cause.NoSuchElementError(`${id} has no hash plan`))),
            Effect.runPromise,
        );
    }

    // --- [EXECUTION]

    spawned(file: string, args: readonly string[]): Spawned<SpawnSyncOptionsWithBufferEncoding>;
    spawned<O extends SpawnSyncOptions>(file: string, args: readonly string[], options: O, set?: Record.ReadonlyRecord<string, string>): Spawned<O>;
    spawned(file: string, args: readonly string[], options: SpawnSyncOptions = {}, set: Record.ReadonlyRecord<string, string> = {}): Spawned<SpawnSyncOptions> {
        return limitToTest(file, args, { cwd: this.root, env: environment(this.root, set), ...options });
    }
    context(graph: ProjectGraph, projectName: string, targetName: string, configurationName?: string): ExecutorContext {
        return {
            root: this.root,
            cwd: this.root,
            isVerbose: false,
            projectName,
            targetName,
            ...(configurationName === undefined ? {} : { configurationName }),
            projectGraph: graph,
            ...(targetName in (graph.nodes[projectName]?.data.targets ?? {}) && { taskGraph: taskGraph(graph, [projectName], [targetName], configurationName) }),
            projectsConfigurations: readProjectsConfigurationFromProjectGraph(graph),
            nxJsonConfiguration: readNxJson(this.root),
        };
    }
    execute<O, R>(execute: (options: O, context: ExecutorContext) => Promise<R> | AsyncIterable<R>, graph: ProjectGraph, project: string, target: string, configuration?: string, overrides: object = {}): Promise<R> {
        const context = this.context(graph, project, target, configuration);
        const ran = execute({ ...readTargetOptions<O>({ project, target, ...(configuration === undefined ? {} : { configuration }) }, context), ...overrides }, context);
        return Symbol.asyncIterator in ran ? getLastValueFromAsyncIterableIterator(ran) : ran;
    }
    batch<R>(execute: (tasks: TaskGraph, options: Readonly<Record<string, object>>, overrides: unknown, context: ExecutorContext) => AsyncIterable<{ readonly task: string; readonly result: R }>, graph: ProjectGraph, projects: readonly [string, ...string[]], target: string, overrides: object = {}) {
        const [context, tasks] = [this.context(graph, projects[0], target), taskGraph(graph, projects, [target])];
        const options = Record.map(tasks.tasks, ({ target: at }) => ({ ...readTargetOptions<object>(at, context), ...overrides }));
        return globalThis.Array.fromAsync(execute(tasks, options, {}, context), ({ task, result }): readonly [string, R] => [task, result]).then(Record.fromEntries);
    }
    run(graph: ProjectGraph, project: string, target: string, configuration?: string) {
        return this.execute(runCommands, graph, project, target, configuration)
            .then((task) => task.getResults())
            .then(({ code, terminalOutput }) => ({ success: code === 0, terminalOutput }));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const workspaces: {
    readonly active: Workspace[];
    origin: { readonly cwd: string; readonly root: string; readonly pixi: Readonly<Record<string, string>> } | undefined;
} = {
    active: [],
    origin: undefined,
};

const enterWorkspace = (shared = false) => {
    if (workspaces.origin === undefined) {
        const pixi = Record.filter(env, (value, name): value is string => Predicate.isString(value) && name.startsWith('PIXI_'));
        workspaces.origin = { cwd: cwd(), root: workspaceRoot, pixi };
        Record.keys(pixi).forEach((name) => {
            Reflect.deleteProperty(env, name);
        });
    }
    const workspace = new Workspace();
    if (shared) {
        workspaces.active.unshift(workspace);
    } else {
        workspaces.active.push(workspace);
    }
    const current = workspaces.active.at(-1);
    if (current !== undefined) {
        chdir(current.root);
        setWorkspaceRoot(current.root);
        resetWorkspaceContext();
    }
    return {
        workspace,
        [Symbol.dispose]: () => {
            const index = workspaces.active.indexOf(workspace);
            if (index !== -1) {
                workspaces.active.splice(index, 1);
            }
            const next = workspaces.active.at(-1);
            if (next !== undefined) {
                chdir(next.root);
                setWorkspaceRoot(next.root);
            } else if (workspaces.origin !== undefined) {
                chdir(workspaces.origin.cwd);
                setWorkspaceRoot(workspaces.origin.root);
                Object.assign(env, workspaces.origin.pixi);
                workspaces.origin = undefined;
            }
            workspace[Symbol.dispose]();
            resetWorkspaceContext();
        },
    };
};

const openWorkspace = (finished: (close: () => void) => void, shared = false) => {
    const entered = enterWorkspace(shared);
    finished(() => entered[Symbol.dispose]());
    return entered.workspace;
};

const it = test
    .extend('workspace', ({ onTestFinished: finished }) => openWorkspace(finished))
    .extend('fileWorkspace', { scope: 'file' }, ({}, { onCleanup }) => openWorkspace(onCleanup, true))
    .extend('scratch', ({}, { onCleanup }) => {
        const made = new DisposableStack();
        onCleanup(() => made.dispose());
        return (prefix: string) => made.use(mkdtempDisposableSync(join(realpathSync(tmpdir()), prefix))).path;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { limitToTest, environment, it, listen, outputs, replacePath, refusalCases, prependPath, taskTimes, targetOptions, taskGraph, typescript, unportable, versionActions, Workspace };
