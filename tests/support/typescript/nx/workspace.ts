import { execFileSync, type SpawnSyncOptions, type SpawnSyncOptionsWithBufferEncoding } from 'node:child_process';
import { globSync, mkdirSync, mkdtempDisposableSync, readdirSync, realpathSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import { url } from 'node:inspector';
import { devNull, tmpdir } from 'node:os';
import { basename, delimiter, dirname, join, relative, resolve } from 'node:path';
import { chdir, cwd, env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { type ExecutorContext, type NxJsonConfiguration, type NxPlugin, type ProjectConfiguration, type ProjectGraph, readJsonFile, readProjectsConfigurationFromProjectGraph, readTargetOptions, type Target, type TargetConfiguration, type TaskGraphExecutor, type Tree } from '@nx/devkit';
import { interpolate, readNxJsonFromDisk } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, DateTime, Duration, Effect, Match, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { Zip } from 'effect/encoding';
import type { VersionActions } from 'nx/release';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { getLastValueFromAsyncIterableIterator, LoadedNxPlugin, retrieveProjectConfigurations } from 'nx/src/devkit-internals';
import { runCommands } from 'nx/src/executors/run-commands/run-commands.impl';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { HashPlanInspector } from 'nx/src/hasher/hash-plan-inspector';
import { getFilesForOutputsBatch, ReadinessProbe } from 'nx/src/native';
import { ProjectJsonProjectsPlugin } from 'nx/src/plugins/project-json/build-nodes/project-json';
import { buildProjectGraphUsingProjectFileMap } from 'nx/src/project-graph/build-project-graph';
import { formatProjectGraphError, isProjectConfigurationsError } from 'nx/src/project-graph/error-types';
import type { FileMapCache } from 'nx/src/project-graph/nx-deps-cache';
import { retrieveWorkspaceFiles } from 'nx/src/project-graph/utils/retrieve-workspace-files';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getReadyWhen } from 'nx/src/tasks-runner/readiness/ready-when';
import { resetWorkspaceContext } from 'nx/src/utils/workspace-context';
import workspaceRootModule, { setWorkspaceRoot } from 'nx/src/utils/workspace-root';
import { expect, type RunnerTestCase, test, TestRunner, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Spawned<O> = readonly [file: string, args: readonly string[], options: O];

type Task = Omit<Target, 'configuration'> & { readonly graph: ProjectGraph; readonly configuration?: string | undefined };
type WorkspaceFrame = { readonly cwd: string; readonly workspaceRoot: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPORTING = Duration.seconds(5);
const FILE_HOOK_TIMEOUT = Duration.minutes(2);
const TEMP_ROOT = realpathSync(tmpdir());
const DEFAULT_PLUGINS = [await import('nx/src/plugins/package-json'), ProjectJsonProjectsPlugin].map((plugin) => new LoadedNxPlugin(plugin, plugin.name));

// --- [MODELS] --------------------------------------------------------------------------

const decodeManifest = Schema.decodeUnknownSync(
    Schema.Struct({
        name: Schema.String,
        version: Schema.optionalKey(Schema.String),
        bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])),
    }),
);
const Routed = Schema.Struct({ plugin: Schema.String, options: Schema.Struct({ outputPath: Schema.String }) });
const decodeWorkingDirectory = Schema.decodeUnknownResult(Schema.Struct({ cwd: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const writeScripts = (folder: string, scripts: Record.ReadonlyRecord<string, string>, path: string) => {
    mkdirSync(folder, { recursive: true });
    Record.toEntries(scripts).forEach(([name, body]) => writeFileSync(join(folder, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 }));
    vi.stubEnv('PATH', path);
};

const inputPaths = (inputs: NonNullable<TargetConfiguration['inputs']>) =>
    inputs.flatMap((input) =>
        Match.value(input).pipe(
            Match.when(Predicate.isString, (path) => [path]),
            Match.when({ fileset: Match.string }, ({ fileset }) => [fileset]),
            Match.when({ json: Match.string }, ({ json }) => [json]),
            Match.orElse(() => []),
        ),
    );

const optionCwds = (options: unknown, field: string) => {
    const nested = ['commands', 'cacheCommands'].flatMap((key) => (Predicate.hasProperty(options, key) && globalThis.Array.isArray(options[key]) ? options[key].map((entry: unknown, index: number) => ({ field: `${field}.${key}.${index}`, entry })) : []));
    return Array.filterMap([{ field, entry: options }, ...nested], (row) => Result.map(decodeWorkingDirectory(row.entry), ({ cwd: path }) => ({ field: `${row.field}.cwd`, path })));
};

// --- [SERVICES] ------------------------------------------------------------------------

class Workspace {
    // --- [LIFECYCLE]

    static #scope = Option.none<{ readonly origin: WorkspaceFrame; readonly entered: readonly Workspace[] }>();
    readonly #temp = mkdtempDisposableSync(join(TEMP_ROOT, 'nx-workspace-'));
    readonly root = realpathSync(this.#temp.path);

    static get it() {
        const value = test
            .extend('workspace', ({ onTestFinished }) => Workspace.enter(onTestFinished))
            .extend('fileWorkspace', { scope: 'file' }, ({}, { onCleanup }) => Workspace.enter(onCleanup, true))
            .extend('scratch', ({}, { onCleanup }) => {
                const made = new DisposableStack();
                onCleanup(() => made.dispose());
                return (prefix: string) => made.use(mkdtempDisposableSync(join(TEMP_ROOT, prefix))).path;
            });
        Object.defineProperty(Workspace, 'it', { value, configurable: true });
        return value;
    }

    static enter(onCleanup: (dispose: () => void) => void, shared = false) {
        const workspace = new Workspace();
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', undefined);
        vi.stubEnv('CACHE_DIR', join(workspace.root, '.cache'));
        const { origin, entered } = Option.getOrElse(Workspace.#scope, () => ({ origin: { cwd: cwd(), workspaceRoot: workspaceRootModule.workspaceRoot }, entered: [] }));
        Workspace.#activate(origin, shared ? [workspace, ...entered] : [...entered, workspace]);
        onCleanup(() => workspace[Symbol.dispose]());
        return workspace;
    }
    static #activate(origin: WorkspaceFrame, entered: readonly Workspace[]) {
        const frame = Option.match(Array.last(entered), { onNone: () => origin, onSome: (current) => ({ cwd: current.root, workspaceRoot: current.root }) });
        chdir(frame.cwd);
        setWorkspaceRoot(frame.workspaceRoot);
        resetWorkspaceContext();
        Workspace.#scope = Option.liftPredicate({ origin, entered }, (state) => Array.isReadonlyArrayNonEmpty(state.entered));
    }
    [Symbol.dispose]() {
        if (Option.isSome(Workspace.#scope)) {
            const { origin, entered } = Workspace.#scope.value;
            Workspace.#activate(
                origin,
                entered.filter((workspace) => workspace !== this),
            );
        }
        this.#temp[Symbol.dispose]();
    }

    // --- [FILES]

    static readonly typescript = ['typescript', import.meta.resolve('@typescript/native/package.json')] as const;

    write(files: Readonly<Record<string, string | Uint8Array>>) {
        Record.toEntries(files).forEach(([path, content]) => {
            mkdirSync(dirname(join(this.root, path)), { recursive: true });
            writeFileSync(join(this.root, path), content);
        });
        return this;
    }
    zip(path: string, entries: Readonly<Record<string, string | Uint8Array>>) {
        return Stream.fromIterable(Record.toEntries(entries))
            .pipe(
                Stream.map(([name, content]) => Zip.file(name, content)),
                Stream.pipeThroughChannel(Zip.encode()),
                Stream.mkUint8Array,
                Effect.runPromise,
            )
            .then((bytes) => this.write({ [path]: bytes }));
    }
    remove(...paths: readonly string[]) {
        paths.forEach((path) => unlinkSync(join(this.root, path)));
        return this;
    }
    install(...manifests: readonly (string | readonly [name: string, manifest: string])[]) {
        const modules = join(this.root, 'node_modules');
        const bins = join(this.root, 'node_modules/.bin');
        mkdirSync(bins, { recursive: true });
        manifests.forEach((entry) => {
            const [named, manifest] = Predicate.isString(entry) ? [undefined, fileURLToPath(entry)] : [entry[0], fileURLToPath(entry[1])];
            const { name, bin = {} } = decodeManifest(readJsonFile(manifest));
            const at = join(modules, named ?? name);
            mkdirSync(dirname(at), { recursive: true });
            symlinkSync(dirname(manifest), at, 'dir');
            Record.toEntries(Predicate.isString(bin) ? { [basename(name)]: bin } : bin).forEach(([command, path]) => symlinkSync(relative(bins, join(at, path)), join(bins, command)));
        });
        return this;
    }
    files(...ignored: readonly string[]) {
        const omitted = new Set(ignored.map((folder) => resolve(this.root, folder)));
        const leaves = (folder: string): Iterable<string> =>
            readdirSync(folder, { withFileTypes: true })
                .values()
                .flatMap((entry) => {
                    const path = join(folder, entry.name);
                    const kept = !omitted.has(path);
                    const children = kept && entry.isDirectory() ? leaves(path) : [];
                    return kept && entry.isFile() ? [relative(this.root, path)] : children;
                });
        return new Set(omitted.has(this.root) ? [] : leaves(this.root));
    }
    committed(...tags: readonly string[]) {
        const git = (...args: readonly string[]) => execFileSync(...this.spawned('git', args, { env: { GIT_CONFIG_GLOBAL: devNull, GIT_CONFIG_NOSYSTEM: '1', GIT_AUTHOR_NAME: 'Suite', GIT_AUTHOR_EMAIL: 'suite@example.com', GIT_COMMITTER_NAME: 'Suite', GIT_COMMITTER_EMAIL: 'suite@example.com' } }));
        git('init', '--quiet', '--initial-branch=main');
        git('add', '.');
        git('commit', '--quiet', '--message', 'base');
        tags.forEach((tag) => {
            git('tag', '--annotate', tag, '--message', tag);
        });
        return git;
    }

    // --- [PROCESSES]

    static spawned(file: string, args: readonly string[]): Spawned<SpawnSyncOptionsWithBufferEncoding>;
    static spawned<O extends SpawnSyncOptions>(file: string, args: readonly string[], options: O): Spawned<O>;
    static spawned(file: string, args: readonly string[], options: SpawnSyncOptions = {}): Spawned<SpawnSyncOptions> {
        const current = TestRunner.getCurrentTest<RunnerTestCase | undefined>();
        const now = DateTime.toEpochMillis(DateTime.nowUnsafe());
        const left = current === undefined ? Duration.toMillis(FILE_HOOK_TIMEOUT) : Math.max(1, (current.result?.startTime ?? now) + current.timeout - now);
        return [file, file === execPath && url() === undefined ? [`--process-timeout=${Math.max(1, left - Duration.toMillis(REPORTING))}ms`, '--process-timeout-worker-stacks', ...args] : args, { ...options, timeout: left }];
    }
    static prependPath(folder: string, scripts: Record.ReadonlyRecord<string, string>) {
        writeScripts(folder, scripts, Array.dedupe([folder, ...(env['PATH']?.split(delimiter) ?? [])]).join(delimiter));
    }
    static replacePath(folder: string, scripts: Record.ReadonlyRecord<string, string>) {
        writeScripts(folder, scripts, folder);
    }
    environment(set: NodeJS.ProcessEnv = {}) {
        const inherited = Record.filter(env, (value, name): value is string => Predicate.isString(value) && !['NX_', 'VITEST', 'npm_'].some((prefix) => name.startsWith(prefix)) && !['NODE_ENV', 'NO_COLOR', 'VIRTUAL_ENV', 'GITHUB_ACTIONS'].includes(name));
        return {
            ...inherited,
            NX_DAEMON: 'false',
            NX_TUI: 'false',
            NX_WORKSPACE_DATA_DIRECTORY: join(this.root, '.nx', 'workspace-data'),
            NUGET_PACKAGES: join(Option.match(Workspace.#scope, { onNone: () => workspaceRootModule.workspaceRoot, onSome: ({ origin }) => origin.workspaceRoot }), '.cache', 'nuget', 'packages'),
            FORCE_COLOR: '0',
            PATH: [join(this.root, 'node_modules/.bin'), ...Option.toArray(Record.get(inherited, 'PATH'))].join(delimiter),
            ...set,
        };
    }
    spawned(file: string, args: readonly string[]): Spawned<SpawnSyncOptionsWithBufferEncoding>;
    spawned<O extends SpawnSyncOptions>(file: string, args: readonly string[], options: O): Spawned<O>;
    spawned(file: string, args: readonly string[], options: SpawnSyncOptions = {}): Spawned<SpawnSyncOptions> {
        return Workspace.spawned(file, args, { cwd: this.root, ...options, env: this.environment(options.env) });
    }

    // --- [GRAPH]

    static outputPath(plugin: string, projectName: string) {
        return Array.findFirst(readNxJsonFromDisk().plugins ?? [], (row) => Option.filter(Schema.decodeUnknownOption(Routed)(row), (decoded) => decoded.plugin === plugin)).pipe(Option.map(({ options }) => join(workspaceRootModule.workspaceRoot, interpolate(options.outputPath, { projectName }))));
    }
    static graphOf(projects: (ProjectConfiguration & { readonly name: string }) | Record.ReadonlyRecord<string, ProjectConfiguration>, dependencies: ProjectGraph['dependencies'] = {}): ProjectGraph {
        const entries = Match.value(projects).pipe(
            Match.when(
                (value): value is ProjectConfiguration & { readonly name: string } => Predicate.hasProperty(value, 'name') && Predicate.isString(value.name) && Predicate.hasProperty(value, 'root') && Predicate.isString(value.root),
                (value): readonly (readonly [string, ProjectConfiguration])[] => [[value.name, value]],
            ),
            Match.orElse((record) => Record.toEntries(record)),
        );
        return {
            nodes: Record.fromEntries(
                entries.map(([name, data]): readonly [string, ProjectGraph['nodes'][string]] => [
                    name,
                    {
                        name,
                        type: data.projectType === 'application' ? 'app' : 'lib',
                        data: { name, ...data },
                    },
                ]),
            ),
            dependencies: { ...Record.fromEntries(entries.map(([name]) => [name, []])), ...dependencies },
        };
    }
    static taskGraph({ graph, projects, targets, configuration, overrides = {} }: { readonly graph: ProjectGraph; readonly projects: readonly string[]; readonly targets: readonly string[]; readonly configuration?: string | undefined; readonly overrides?: Record.ReadonlyRecord<string, unknown> }) {
        return createTaskGraph(graph, {}, [...projects], [...targets], configuration, { ...overrides });
    }
    static #task({ graph, project, target, configuration }: Task, overrides: Record.ReadonlyRecord<string, unknown> = {}) {
        const tasks = Workspace.taskGraph({ graph, projects: [project], targets: [target], configuration, overrides });
        return {
            tasks,
            task: Option.getOrThrowWith(
                Array.findFirst(Record.values(tasks.tasks), (each) => each.target.project === project && each.target.target === target),
                () => new Cause.NoSuchElementError(`${project} has no task ${target} in the task graph`),
            ),
        };
    }
    static outputs(task: Task, overrides: Record.ReadonlyRecord<string, unknown> = {}) {
        return Workspace.#task(task, overrides).task.outputs;
    }
    static targetOptions<S extends Schema.Constraint>(schema: S, task: Task) {
        const root = workspaceRootModule.workspaceRoot;
        return Schema.decodeUnknownPromise(Schema.toEncoded(schema))(readTargetOptions(Workspace.#task(task).task.target, { root, cwd: root, isVerbose: false, projectGraph: task.graph, projectsConfigurations: readProjectsConfigurationFromProjectGraph(task.graph), nxJsonConfiguration: readNxJson(root) }));
    }
    static unportable(graph: ProjectGraph) {
        return Record.values(graph.nodes)
            .flatMap(({ name, data: { root, namedInputs = {}, targets = {} } }) => [
                { project: name, field: 'root', path: root },
                ...Record.collect(namedInputs, (group, entries) => inputPaths(entries).map((path) => ({ project: name, field: `namedInputs.${group}`, path }))).flat(),
                ...Record.collect(targets, (target, { inputs = [], outputs = [], options, configurations = {} }) =>
                    [
                        ...inputPaths(inputs).map((path) => ({ field: `${target}.inputs`, path })),
                        ...outputs.map((path) => ({ field: `${target}.outputs`, path })),
                        ...optionCwds(options, `${target}.options`),
                        ...Record.collect(configurations, (configuration, stated) => optionCwds(stated, `${target}.configurations.${configuration}`)).flat(),
                    ].map((entry) => ({ project: name, ...entry })),
                ).flat(),
            ])
            .filter(({ path }) => /\\|^!?(?:\/|[A-Za-z]:)/u.test(path));
    }
    graph<T>(plugin: Pick<NxPlugin<T>, 'createNodes' | 'createDependencies'>, options?: T): Promise<ProjectGraph> {
        return this.built(plugin, options).then(({ projectGraph }) => projectGraph);
    }
    built<T>({ createNodes, createDependencies }: Pick<NxPlugin<T>, 'createNodes' | 'createDependencies'>, options?: T, files: FileMapCache | null = null) {
        return Effect.gen({ self: this }, function* () {
            resetWorkspaceContext();
            const specifiedPlugins = [
                new LoadedNxPlugin(
                    {
                        name: 'plugin-under-test',
                        ...(createNodes === undefined ? {} : { createNodes: [createNodes[0], (matched, _, context) => createNodes[1](matched, options, context)] }),
                        ...(createDependencies === undefined ? {} : { createDependencies: (_, context) => createDependencies(options, context) }),
                    },
                    'plugin-under-test',
                ),
            ];
            const read = yield* Effect.tryPromise({
                try: () => retrieveProjectConfigurations({ specifiedPlugins, defaultPlugins: DEFAULT_PLUGINS }, this.root, readNxJson(this.root)),
                catch: (cause) =>
                    new Cause.UnknownError(
                        cause,
                        Match.value(cause).pipe(
                            Match.when(isProjectConfigurationsError, (error) => {
                                const { title, bodyLines } = formatProjectGraphError(error, env['NX_VERBOSE_LOGGING'] === 'true');
                                return [title, ...bodyLines].join('\n');
                            }),
                            Match.when(Predicate.isError, ({ message }) => message),
                            Match.orElse(() => 'Nx could not read project configurations'),
                        ),
                    ),
            });
            const { fileMap, rustReferences } = yield* Effect.promise(() => retrieveWorkspaceFiles(this.root, read.projectRootMap));
            const modules = join(this.root, 'node_modules');
            const installed = Record.fromEntries(
                globSync(['*/package.json', '@*/*/package.json'], { cwd: modules, followSymlinks: true }).flatMap((file) => {
                    const manifest = realpathSync(join(modules, file));
                    const { version } = decodeManifest(readJsonFile(manifest));
                    const packageName = NxWorkspace.normalizeRoot(dirname(file));
                    const name = `npm:${packageName}`;
                    return version === undefined || NxWorkspace.isWorkspacePath(relative(this.root, manifest)) ? [] : [[name, { name, type: 'npm', data: { packageName, version } }] as const];
                }),
            );
            return yield* Effect.promise(() => buildProjectGraphUsingProjectFileMap(read.projects, { ...installed, ...read.externalNodes }, fileMap, rustReferences, files, specifiedPlugins, read.sourceMaps));
        }).pipe(Effect.ensuring(Effect.sync(resetWorkspaceContext)), Effect.runPromise);
    }
    cached(task: Task) {
        return new Set(getFilesForOutputsBatch(this.root, [Workspace.outputs(task)]).flat());
    }
    ready(task: Task, overrides: Record.ReadonlyRecord<string, unknown> = {}) {
        return getReadyWhen(Workspace.#task(task, overrides).task, task.graph, readProjectsConfigurationFromProjectGraph(task.graph).projects, this.root, env);
    }
    poll(task: Task, overrides: Record.ReadonlyRecord<string, unknown> = {}) {
        const probe = Option.filter(Option.fromNullishOr(this.ready(task, overrides)), ({ kind }) => kind !== 'signal' && kind !== 'logMatches');
        return (within: Duration.Input) =>
            Effect.fromOption(probe, () => new Cause.NoSuchElementError(`${task.project}:${task.target} states no url, port, or command readiness probe`)).pipe(
                Effect.flatMap((stated) => Effect.promise(() => new ReadinessProbe({ ...stated, timeout: Duration.toMillis(within) }, this.root).wait())),
                Effect.runPromise,
            );
    }

    // --- [HASHING]

    hashed(task: Task, variables: NodeJS.ProcessEnv = env) {
        const { tasks, task: found } = Workspace.#task(task);
        return createTaskHasher(task.graph, readNxJson(this.root))
            .hashTask(found, tasks, variables)
            .then(({ value }) => value);
    }
    planned(task: Task, excluded = false) {
        const inspector = new HashPlanInspector(task.graph, this.root);
        const { target, id } = Workspace.#task(task).task;
        return inspector.init().then(() => Option.getOrThrowWith(Record.get(inspector.inspectTaskInputs(target, {}, {}, excluded), id), () => new Cause.NoSuchElementError(`${id} has no hash plan`)));
    }

    // --- [EXECUTION]

    context({ graph, project, target, configuration }: Task): ExecutorContext {
        return {
            root: this.root,
            cwd: this.root,
            isVerbose: false,
            projectName: project,
            targetName: target,
            ...(configuration === undefined ? {} : { configurationName: configuration }),
            projectGraph: graph,
            ...(target in (graph.nodes[project]?.data.targets ?? {}) && { taskGraph: Workspace.taskGraph({ graph, projects: [project], targets: [target], configuration }) }),
            projectsConfigurations: readProjectsConfigurationFromProjectGraph(graph),
            nxJsonConfiguration: readNxJson(this.root),
        };
    }
    execute<O, R>(executor: (options: O, context: ExecutorContext) => Promise<R> | AsyncIterable<R>, task: Task, overrides: object = {}): Promise<R> {
        const context = this.context(task);
        const ran = executor({ ...readTargetOptions<O>(Workspace.#task(task).task.target, context), ...overrides }, context);
        return Symbol.asyncIterator in ran ? getLastValueFromAsyncIterableIterator(ran) : ran;
    }
    batch<R>(executor: (...args: Parameters<TaskGraphExecutor<object>>) => AsyncIterable<{ readonly task: string; readonly result: R }>, { graph, projects, target }: { readonly graph: ProjectGraph; readonly projects: Array.NonEmptyReadonlyArray<string>; readonly target: string }, overrides: object = {}) {
        const context = this.context({ graph, project: Array.headNonEmpty(projects), target });
        const tasks = Workspace.taskGraph({ graph, projects, targets: [target] });
        const options = Record.map(tasks.tasks, (each) => ({ ...readTargetOptions<object>(each.target, context), ...overrides }));
        return globalThis.Array.fromAsync(executor(tasks, options, {}, context), ({ task, result }): readonly [string, R] => [task, result]).then(Record.fromEntries);
    }
    static taskTimes(from: number, to: number): unknown {
        const instant = Schema.Finite.check(Schema.isBetween({ minimum: from, maximum: to }));
        return expect.schemaMatching(Schema.toStandardSchemaV1(Schema.Struct({ startTime: instant, endTime: instant }).check(Schema.makeFilter(({ startTime, endTime }) => startTime <= endTime || `ends at ${endTime} before it starts at ${startTime}`))));
    }
    run(task: Task) {
        return this.execute(runCommands, task)
            .then((ran) => ran.getResults())
            .then(({ code, terminalOutput }) => ({ success: code === 0, terminalOutput }));
    }

    // --- [RELEASE]

    static versionActions<A extends VersionActions>(
        Actions: new (...args: ConstructorParameters<typeof VersionActions>) => A,
        { tree, graph, project, release = { projects: [project], projectsRelationship: 'independent' } }: { readonly tree: Tree; readonly graph: ProjectGraph; readonly project: string; readonly release?: NxJsonConfiguration['release'] | undefined },
    ) {
        return Effect.gen(function* () {
            const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(graph, {}, release));
            const [node, [name, group]] = yield* Effect.fromOption(Option.all([Record.get(graph.nodes, project), Record.findFirst(nxReleaseConfig?.groups ?? {}, ({ projects }) => projects.includes(project))]), () => new Cause.UnknownError(error, `${project} is no project of one release group`));
            const actions = new Actions({ ...Struct.omit(group, ['docker']), name, resolvedVersionPlans: false }, node, { ...group.version, versionActionsOptions: node.data.release?.version?.versionActionsOptions ?? group.version.versionActionsOptions, manifestRootsToUpdate: [], dockerOptions: {} });
            yield* Effect.promise(() => actions.init(tree));
            return actions;
        }).pipe(Effect.runPromise);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workspace };
