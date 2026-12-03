import { execFileSync, type SpawnSyncOptions, type SpawnSyncOptionsWithBufferEncoding } from 'node:child_process';
import { once } from 'node:events';
import { mkdirSync, mkdtempDisposableSync, mkdtempSync, readdirSync, realpathSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import { createServer, type RequestListener } from 'node:http';
import { url } from 'node:inspector';
import { devNull, tmpdir } from 'node:os';
import { basename, delimiter, dirname, join, relative } from 'node:path';
import { chdir, cwd, env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { type ExecutorContext, type NxJsonConfiguration, type NxPlugin, type ProjectGraph, readJsonFile, readProjectsConfigurationFromProjectGraph, readTargetOptions, type TaskGraph, type Tree } from '@nx/devkit';
import { inside } from '@rasm/nx/files';
import { Array, Cause, DateTime, Duration, Effect, Option, Predicate, Record, Schema } from 'effect';
import type { VersionActions } from 'nx/release';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { LoadedNxPlugin, retrieveProjectConfigurations } from 'nx/src/devkit-internals';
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

// --- [MODELS] --------------------------------------------------------------------------

const Runnable = Schema.Struct({ executor: Schema.Literal('nx:run-commands') }).annotate({ description: 'A target of the project graph that nx:run-commands runs' });

const Manifest = Schema.Struct({
    name: Schema.String,
    bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])),
}).annotate({ description: 'The name and bin field of an installed package.json, a string bin naming one command after the unscoped package name' });

const Listening = Schema.Struct({ port: Schema.Int }).annotate({ description: 'The address a TCP server returns once listening, its port the one the system chose' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const environment = (root: string, set: Record.ReadonlyRecord<string, string> = {}) => {
    const inherited = Record.filter(env, (value, name): value is string => Predicate.isString(value) && !['NX_', 'VITEST', 'npm_'].some((prefix) => name.startsWith(prefix)) && !['NODE_ENV', 'NO_COLOR', 'VIRTUAL_ENV', 'GITHUB_ACTIONS'].includes(name));
    return { ...inherited, NX_DAEMON: 'false', NX_TUI: 'false', FORCE_COLOR: '0', PATH: [join(root, 'node_modules/.bin'), ...Option.toArray(Record.get(inherited, 'PATH'))].join(delimiter), ...set };
};

function bounded(file: string, args: readonly string[]): Spawned<SpawnSyncOptionsWithBufferEncoding>;
function bounded<O extends SpawnSyncOptions>(file: string, args: readonly string[], options: O): Spawned<O>;
function bounded(file: string, args: readonly string[], options: SpawnSyncOptions = {}): Spawned<SpawnSyncOptions> {
    const { timeout, result } = Option.getOrThrowWith(Option.fromUndefinedOr(TestRunner.getCurrentTest<RunnerTestCase | undefined>()), () => new Cause.NoSuchElementError(`${file} spawns outside a test, whose timeout bounds the child`));
    const now = DateTime.toEpochMillis(DateTime.nowUnsafe());
    const left = Math.max(1, (result?.startTime ?? now) + timeout - now);
    return [file, file === execPath && url() === undefined ? [`--process-timeout=${Math.max(1, left - Duration.toMillis(REPORTING))}ms`, ...args] : args, { ...options, timeout: left }];
}

const refusing = (tool: string) => {
    const command = Schema.String.check(Schema.isPattern(new RegExp(`^${RegExp.escape(tool)} `, 'u')));
    return [
        { case: 'a missing executable', scripts: {}, refusal: Schema.TaggedStruct('PlatformError', { reason: Schema.TaggedStruct('NotFound', { method: Schema.Literal('spawn'), pathOrDescriptor: command }) }) },
        { case: 'a non-zero exit', scripts: { [tool]: 'echo refused >&2\nexit 3' }, refusal: new RegExp(`^${RegExp.escape(tool)} .*exited 3\nrefused$`, 'u') },
    ];
};

const scripted = (folder: string, scripts: Record.ReadonlyRecord<string, string>, path: string) => {
    mkdirSync(folder, { recursive: true });
    Record.toEntries(scripts).forEach(([name, body]) => writeFileSync(join(folder, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 }));
    vi.stubEnv('PATH', path);
    onTestFinished(() => {
        vi.unstubAllEnvs();
    });
};

const pathed = (folder: string, scripts: Record.ReadonlyRecord<string, string>) => scripted(folder, scripts, folder);

const shimmed = (folder: string, scripts: Record.ReadonlyRecord<string, string>) => scripted(folder, scripts, Array.dedupe([folder, ...(env['PATH']?.split(delimiter) ?? [])]).join(delimiter));

const graphed = Effect.fnUntraced(function* <T>(root: string, { createNodes, createDependencies }: Pick<NxPlugin<T>, 'createNodes' | 'createDependencies'>, options: T | undefined, files: FileMapCache | null) {
    resetWorkspaceContext();
    const bound: NxPlugin = {
        name: 'plugin-under-test',
        ...(createNodes === undefined ? {} : { createNodes: [createNodes[0], (matched, _, context) => createNodes[1](matched, options, context)] }),
        ...(createDependencies === undefined ? {} : { createDependencies: (_, context) => createDependencies(options, context) }),
    };
    const loaded = new LoadedNxPlugin(bound, { plugin: bound.name });
    const defaults = [new LoadedNxPlugin({ name: packageJsonName, createNodes: packageJsonNodes }, { plugin: packageJsonName }), new LoadedNxPlugin(ProjectJsonProjectsPlugin, { plugin: ProjectJsonProjectsPlugin.name })];
    const read = yield* Effect.promise(() => retrieveProjectConfigurations({ specifiedPlugins: [loaded], defaultPlugins: defaults }, root, readNxJson(root)));
    const { fileMap, rustReferences } = yield* Effect.promise(() => retrieveWorkspaceFiles(root, read.projectRootMap));
    return yield* Effect.promise(() => buildProjectGraphUsingProjectFileMap(read.projects, read.externalNodes, fileMap, rustReferences, files, [loaded], read.sourceMaps));
});

const ran = Effect.fnUntraced(function* (context: ExecutorContext, graph: ProjectGraph, project: string, target: string) {
    yield* Schema.decodeUnknownEffect(Runnable)(graph.nodes[project]?.data.targets?.[target]);
    const task = yield* Effect.promise(() => runCommands(readTargetOptions({ project, target, ...(context.configurationName === undefined ? {} : { configuration: context.configurationName }) }, context), context));
    const { code, terminalOutput } = yield* Effect.promise(() => task.getResults());
    return { success: code === 0, terminalOutput };
});

const taskGraph = (graph: ProjectGraph, projects: readonly string[], targets: readonly string[], configuration?: string, overrides: Record.ReadonlyRecord<string, unknown> = {}) => createTaskGraph(graph, {}, [...projects], [...targets], configuration, { ...overrides });

const tasked = (tasks: TaskGraph, project: string, target: string) =>
    Option.getOrThrowWith(
        Array.findFirst(Record.values(tasks.tasks), ({ target: at }) => at.project === project && at.target === target),
        () => new Cause.NoSuchElementError(`${project} has no task ${target} in the task graph`),
    );

const outputs = (graph: ProjectGraph, project: string, target: string, configuration?: string, overrides: Record.ReadonlyRecord<string, unknown> = {}) => tasked(taskGraph(graph, [project], [target], configuration, overrides), project, target).outputs;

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

const spanned = (from: number, to: number): unknown => {
    const instant = Schema.Finite.check(Schema.isBetween({ minimum: from, maximum: to }));
    return expect.schemaMatching(Schema.toStandardSchemaV1(Schema.Struct({ startTime: instant, endTime: instant }).check(Schema.makeFilter(({ startTime, endTime }) => startTime <= endTime || `ends at ${endTime} before it starts at ${startTime}`))));
};

const unportable = (graph: ProjectGraph) => {
    const stated = Object.values(graph.nodes).flatMap(({ name, data: { root, targets = {} } }) => [
        { project: name, field: 'root', path: root },
        ...Record.collect(targets, (target, { inputs = [], outputs: declared = [], options }) => [
            ...[...inputs.filter(Predicate.isString), ...inputs.flatMap((input) => (Predicate.hasProperty(input, 'fileset') && Predicate.isString(input.fileset) ? [input.fileset] : []))].map((path) => ({ project: name, field: `${target}.inputs`, path })),
            ...declared.map((path) => ({ project: name, field: `${target}.outputs`, path })),
            ...(Predicate.hasProperty(options, 'cwd') && Predicate.isString(options.cwd) ? [{ project: name, field: `${target}.options.cwd`, path: options.cwd }] : []),
        ]).flat(),
    ]);
    return stated.filter(({ path }) => path.includes('\\') || path.startsWith('/') || /^[A-Za-z]:/u.test(path));
};

// --- [SERVICES] ------------------------------------------------------------------------

class Workspace {
    readonly root = realpathSync(mkdtempSync(join(tmpdir(), 'nx-workspace-')));

    static readonly scoped = Effect.acquireRelease(
        Effect.sync(() => entered()),
        ({ close }) => Effect.sync(close),
    ).pipe(Effect.map(({ workspace }) => workspace));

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
                .filter((file) => !ignored.some((folder) => inside(folder)(file))),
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
        return Effect.runPromise(graphed(this.root, plugin, options, files));
    }
    cached(graph: ProjectGraph, project: string, target: string, configuration?: string) {
        return new Set(getFilesForOutputsBatch(this.root, [outputs(graph, project, target, configuration)]).flat());
    }
    ready(graph: ProjectGraph, project: string, target: string, overrides: Record.ReadonlyRecord<string, unknown> = {}) {
        return getReadyWhen(tasked(taskGraph(graph, [project], [target], undefined, overrides), project, target), graph, readProjectsConfigurationFromProjectGraph(graph).projects, this.root, env);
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
        return Effect.promise(() => createTaskHasher(graph, readNxJson(this.root)).hashTask(tasked(tasks, project, target), tasks, variables)).pipe(
            Effect.map(({ value }) => value),
            Effect.runPromise,
        );
    }
    planned(graph: ProjectGraph, project: string, target: string, excluded = false) {
        const inspector = new HashPlanInspector(graph, this.root);
        const { id } = tasked(taskGraph(graph, [project], [target]), project, target);
        return Effect.promise(() => inspector.init()).pipe(
            Effect.flatMap(() => Effect.fromOption(Record.get(inspector.inspectTaskInputs({ project, target }, {}, {}, excluded), id), () => new Cause.NoSuchElementError(`${id} has no hash plan`))),
            Effect.runPromise,
        );
    }

    // --- [EXECUTION]

    spawned(file: string, args: readonly string[]): Spawned<SpawnSyncOptionsWithBufferEncoding>;
    spawned<O extends SpawnSyncOptions>(file: string, args: readonly string[], options: O, set?: Record.ReadonlyRecord<string, string>): Spawned<O>;
    spawned(file: string, args: readonly string[], options: SpawnSyncOptions = {}, set: Record.ReadonlyRecord<string, string> = {}): Spawned<SpawnSyncOptions> {
        return bounded(file, args, { cwd: this.root, env: environment(this.root, set), ...options });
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
    execute<R>(execute: (options: unknown, context: ExecutorContext) => R, graph: ProjectGraph, project: string, target: string, configuration?: string, overrides: object = {}) {
        const context = this.context(graph, project, target, configuration);
        return execute({ ...readTargetOptions<object>({ project, target, ...(configuration === undefined ? {} : { configuration }) }, context), ...overrides }, context);
    }
    batch<R>(batch: (tasks: TaskGraph, options: unknown, overrides: unknown, context: ExecutorContext) => AsyncIterable<{ readonly task: string; readonly result: R }>, graph: ProjectGraph, projects: readonly [string, ...string[]], target: string, overrides: object = {}) {
        const [context, tasks] = [this.context(graph, projects[0], target), taskGraph(graph, projects, [target])];
        const results = batch(
            tasks,
            Record.map(tasks.tasks, ({ target: at }) => ({ ...readTargetOptions<object>(at, context), ...overrides })),
            {},
            context,
        );
        return globalThis.Array.fromAsync(results, ({ task, result }): readonly [string, R] => [task, result]).then(Record.fromEntries);
    }
    run(graph: ProjectGraph, projectName: string, targetName: string, configurationName?: string) {
        return ran(this.context(graph, projectName, targetName, configurationName), graph, projectName, targetName).pipe(Effect.runPromise);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const entered = () => {
    const [previous, workspace] = [{ cwd: cwd(), root: workspaceRoot, pixi: Record.filter(env, (value, name): value is string => Predicate.isString(value) && name.startsWith('PIXI_')) }, new Workspace()];
    chdir(workspace.root);
    setWorkspaceRoot(workspace.root);
    Record.keys(previous.pixi).forEach((name) => {
        Reflect.deleteProperty(env, name);
    });
    return {
        workspace,
        close: () => {
            chdir(previous.cwd);
            setWorkspaceRoot(previous.root);
            Object.assign(env, previous.pixi);
            rmSync(workspace.root, { recursive: true, force: true, maxRetries: 5 });
            resetWorkspaceContext();
        },
    };
};

const opened = (finished: (close: () => void) => void) => {
    const { workspace, close } = entered();
    finished(close);
    return workspace;
};

const it = test
    .extend('workspace', ({ onTestFinished: finished }) => opened(finished))
    .extend('fileWorkspace', { scope: 'file' }, ({}, { onCleanup }) => opened(onCleanup))
    .extend('scratch', ({}, { onCleanup }) => {
        const made = new DisposableStack();
        onCleanup(() => made.dispose());
        return (prefix: string) => made.use(mkdtempDisposableSync(join(realpathSync(tmpdir()), prefix))).path;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { bounded, environment, it, listen, outputs, pathed, refusing, shimmed, spanned, targetOptions, taskGraph, typescript, unportable, versionActions, Workspace };
