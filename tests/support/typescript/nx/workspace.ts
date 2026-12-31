import { execFileSync, type SpawnSyncOptions, type SpawnSyncOptionsWithBufferEncoding } from 'node:child_process';
import { existsSync, globSync, mkdirSync, mkdtempDisposableSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { url } from 'node:inspector';
import { devNull, tmpdir } from 'node:os';
import { basename, delimiter, dirname, join, posix, relative, resolve, sep } from 'node:path';
import process, { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { type ExecutorContext, type NxJsonConfiguration, type NxPlugin, type ProjectGraph, readJsonFile, readProjectsConfigurationFromProjectGraph, readTargetOptions, type Target, type TaskGraph, type TaskGraphExecutor, type Tree, workspaceRoot } from '@nx/devkit';
import { type FileMapCache, getExecutorNameForTask, getLastValueFromAsyncIterableIterator, readNxJsonFromDisk } from '@nx/devkit/internal';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import { NxRuntime } from '@rasm/nx/runtime';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessError } from '@rasm/process/errors';
import type { ProcessResult } from '@rasm/process/result';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, DateTime, Duration, Effect, Formatter, Option, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Zip } from 'effect/encoding';
import type { VersionActions } from 'nx/release';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { LoadedNxPlugin, resolveImplementation, retrieveProjectConfigurations } from 'nx/src/devkit-internals';
import { runCommands } from 'nx/src/executors/run-commands/run-commands.impl';
import { HashPlanInspector } from 'nx/src/hasher/hash-plan-inspector';
import { InProcessTaskHasher } from 'nx/src/hasher/task-hasher';
import { getFilesForOutputsBatch } from 'nx/src/native';
import { ProjectJsonProjectsPlugin } from 'nx/src/plugins/project-json/build-nodes/project-json';
import { buildProjectGraphUsingProjectFileMap } from 'nx/src/project-graph/build-project-graph';
import { createProjectRootMappings } from 'nx/src/project-graph/utils/find-project-for-path';
import { retrieveWorkspaceFiles } from 'nx/src/project-graph/utils/retrieve-workspace-files';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { calculateReverseDeps, removeTasksFromTaskGraph } from 'nx/src/tasks-runner/utils';
import { getMetadataFromPackageJson } from 'nx/src/utils/package-json';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';
import { afterAll, inject, type RunnerTestCase, test, TestRunner, vi } from 'vitest';
import which from 'which';
import { CaseScope } from '#/case-scope';
import { matchError } from '#/match-error';

// --- [VALUES] --------------------------------------------------------------------------

const BASH = which.sync('bash');
const DEFAULT_PLUGINS = [await import('nx/src/plugins/package-json'), ProjectJsonProjectsPlugin].map((plugin) => new LoadedNxPlugin(plugin, plugin.name));
const FILE_HOOK_TIMEOUT = Duration.minutes(2);
const REPORTING = Duration.seconds(5);
const TOOLS = inject('nxTools');
const TEMP_ROOT = TOOLS?.folder ?? realpathSync(tmpdir());

// --- [TYPES] ---------------------------------------------------------------------------

type Plugin<T> = Partial<Pick<NxPlugin<T>, 'name'>> & Pick<NxPlugin<T>, 'createNodes' | 'createDependencies'>;
type Task = Omit<Target, 'configuration'> & { readonly graph: ProjectGraph; readonly configuration?: string | undefined };

const Failure = Schema.Struct({ message: Schema.String });

class Workspace {
    readonly root;
    readonly #environment;
    readonly #fileMaps = new WeakMap<ProjectGraph, FileMapCache>();
    readonly #folders;
    readonly #temporary;

    constructor() {
        using resources = new DisposableStack();
        this.root = resources.use(mkdtempDisposableSync(join(TEMP_ROOT, 'w-'))).path;
        this.#temporary = resources.use(mkdtempDisposableSync(join(TEMP_ROOT, 't-'))).path;
        const cache = join(this.root, '.cache');
        this.#environment = {
            NX_DAEMON: 'false',
            NX_WORKSPACE_ROOT: this.root,
            CACHE_DIR: cache,
            ...NxWorkspace.isolatedDirectories(join(cache, 'nx')),
            NUGET_PACKAGES: join(this.#temporary, 'nuget'),
            UV_CACHE_DIR: join(this.#temporary, 'uv'),
            UV_LINK_MODE: undefined,
            UV_NO_CACHE: undefined,
            SCCACHE_BASEDIRS: [this.root, this.#temporary].join(delimiter),
            BASH_ENV: undefined,
            TERM: 'dumb',
            ...Struct.Record(['XDG_CONFIG_HOME', 'TMPDIR', 'TMP', 'TEMP'], this.#temporary),
            ...TOOLS?.variables,
        };
        this.#folders = resources.move();
    }

    get printed() {
        return Option.getOrThrowWith(CaseScope.printed(this.#scope), () => new Cause.NoSuchElementError('No executor ran in this case'));
    }

    get #scope() {
        return CaseScope.at(this.root, this.#environment);
    }

    capture<A>(operation: () => Promise<A>): Promise<A> {
        return CaseScope.print(this.#scope, operation);
    }

    // --- [FILES]

    static readonly typescript = ['typescript', import.meta.resolve('@typescript/native/package.json')] as const;

    write(files: Readonly<Record<string, string | Uint8Array | null>>) {
        Record.toEntries(files).forEach(([path, content]) => {
            const file = join(this.root, path);
            mkdirSync(dirname(file), { recursive: true });
            Option.match(Option.fromNullOr(content), { onNone: () => rmSync(file), onSome: (text) => writeFileSync(file, text) });
        });
        return this;
    }

    withEdit<A>(file: string, edit: string | { readonly append: string }, read: () => Promise<A>) {
        const path = join(this.root, file);
        const replace = Predicate.isString(edit);
        const original = replace && !existsSync(path) ? null : readFileSync(path);
        writeFileSync(path, replace ? edit : edit.append, replace ? undefined : { flag: 'a' });
        return Promise.try(read).finally(() => {
            this.write({ [file]: original });
        });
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

    install(...manifests: readonly (string | readonly [name: string, manifest: string] | { readonly root: string })[]) {
        const modules = join(this.root, 'node_modules');
        const bins = join(modules, '.bin');
        mkdirSync(bins, { recursive: true });
        manifests.forEach((entry) => {
            const [linkName, source] = Predicate.isString(entry) || 'root' in entry ? ([undefined, entry] as const) : entry;
            const manifest = Predicate.isString(source) ? fileURLToPath(source) : resolve(this.root, source.root, 'package.json');
            const { name, bin = {} } = decodeManifest(readJsonFile(manifest));
            const linkPath = join(modules, linkName ?? name);
            mkdirSync(dirname(linkPath), { recursive: true });
            symlinkSync(dirname(manifest), linkPath, 'dir');
            Record.toEntries(Predicate.isString(bin) ? { [basename(name)]: bin } : bin).forEach(([command, path]) => symlinkSync(relative(bins, join(linkPath, path)), join(bins, command)));
        });
        return this;
    }

    files(...ignored: readonly string[]) {
        const omitted = new Set(ignored.map((path) => resolve(this.root, path)));
        const listFiles = (folder: string): readonly string[] =>
            readdirSync(folder, { withFileTypes: true })
                .filter((entry) => !omitted.has(join(folder, entry.name)))
                .flatMap((entry) => {
                    const path = join(folder, entry.name);
                    const own = entry.isFile() ? [relative(this.root, path)] : [];
                    return entry.isDirectory() ? listFiles(path) : own;
                });
        return new Set(listFiles(this.root));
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

    commands(scripts: Readonly<Record<string, string>>, { folder = '.bin', path = process.env['PATH'] ?? '' }: { readonly folder?: string; readonly path?: string } = {}) {
        const binFolder = resolve(this.root, folder);
        mkdirSync(binFolder, { recursive: true });
        Record.toEntries(scripts).forEach(([name, body]) => writeFileSync(join(binFolder, name), `#!${BASH}\n${body}\n`, { mode: 0o755 }));
        vi.stubEnv(
            'PATH',
            Array.dedupe([binFolder, ...path.split(delimiter)])
                .filter(String.isNonEmpty)
                .join(delimiter),
        );
        return this;
    }

    nested({ graph, project, target, configuration }: Task, script = 'exit 0') {
        const folder = join(this.#temporary, 'nested');
        const plan = join(folder, 'plan.json');
        const answer = `case "$*" in *--graph=stdout) exec cat '${plan}' ;; esac\n${script}`;
        mkdirSync(folder, { recursive: true });
        writeFileSync(plan, Formatter.formatJson({ tasks: createTaskGraph(graph, {}, [project], [target], configuration, {}) }));
        const existing = (process.env['PATH'] ?? '').split(delimiter).filter(String.isNonEmpty);
        const [local, external] = Array.partition(existing, (entry) => (entry === this.root || entry.startsWith(`${this.root}${sep}`) ? Result.succeed(entry) : Result.fail(entry)));
        this.commands(Struct.Record(['npm', 'npx', 'pnpm', 'yarn', 'bun', 'bunx'], answer), { folder, path: external.join(delimiter) });
        vi.stubEnv('PATH', Array.dedupe([...local, folder, ...external]).join(delimiter));
        return this;
    }

    environment(set: NodeJS.ProcessEnv = {}) {
        const inherited = Record.filter(this.#scope.environment, (value, name): value is string => Predicate.isString(value) && (Object.hasOwn(this.#environment, name) || !/^(?:NODE_ENV$|NX_|VITEST)/v.test(name)));
        return { ...inherited, NX_TUI: 'false', FORCE_COLOR: '0', PATH: [join(this.root, 'node_modules/.bin'), ...Option.toArray(Record.get(inherited, 'PATH'))].join(delimiter), ...set };
    }

    spawned<O extends SpawnSyncOptions = SpawnSyncOptionsWithBufferEncoding>(file: string, args: readonly string[], options?: O) {
        const { timeout = 0 } = TestRunner.getCurrentTest<RunnerTestCase | undefined>() ?? {};
        const reports = file === execPath && url() === undefined;
        const reserve = reports ? Duration.toMillis(REPORTING) : 0;
        const elapsed = timeout > 0 ? DateTime.toEpochMillis(DateTime.nowUnsafe()) - this.#scope.started : 0;
        const left = Option.getOrThrowWith(
            Option.liftPredicate((timeout > 0 ? timeout : Duration.toMillis(FILE_HOOK_TIMEOUT)) - elapsed - reserve, (span) => span > 0),
            () => new Cause.TimeoutError(`${basename(file)} would start ${elapsed} ms into a test limited to ${timeout} ms`),
        );
        const defaults = { cwd: this.root, stdio: 'pipe' as const };
        return [file, [...(reports ? [`--process-timeout=${left}ms`, '--process-timeout-worker-stacks'] : []), ...args], Object.assign(defaults, options, { env: this.environment(options?.env), timeout: left + reserve })] as const;
    }

    runEffect(file: string, args: readonly string[], { accepts, ...options }: { readonly cwd?: string; readonly env?: NodeJS.ProcessEnv; readonly accepts?: Predicate.Predicate<ProcessResult> } = {}) {
        return Effect.suspend(() => {
            const [, words, { cwd, env, timeout }] = this.spawned(file, args, options);
            return runProcess([file, ...words], { cwd, env, timeout, extendEnv: false, accepts });
        });
    }

    run(...call: Parameters<Workspace['runEffect']>) {
        return NxRuntime(this.runEffect(...call));
    }

    // --- [GRAPH]

    graph<T>({ name = NxWorkspace.ownManifest.name, createNodes, createDependencies }: Plugin<T>, options?: T, previous?: ProjectGraph): Promise<ProjectGraph> {
        const attempt = <A>(step: () => Promise<A>) =>
            Effect.tryPromise({
                try: step,
                catch: (error) => {
                    const messages = Option.match(decodeFailure(error), { onNone: () => [globalThis.String(error)], onSome: ({ message, errors }) => [message, ...errors.map(Struct.get('message'))] });
                    const processes = matchError
                        .causes(error)
                        .filter(isExit)
                        .flatMap(({ subject, cwd = '.', reason, stdout, stderr }) => [`process: ${subject}`, `cwd: ${cwd}`, `status: ${Formatter.format(reason)}`, `stdout: ${stdout.trim()}`, `stderr: ${stderr.trim()}`]);
                    return new Cause.UnknownError(error, [...messages, ...processes].join('\n').replaceAll(this.root, '.'));
                },
            });
        const inferred = Effect.gen({ self: this }, function* () {
            const specifiedPlugins = [
                new LoadedNxPlugin({ name, ...(createNodes !== undefined && { createNodes: [createNodes[0], (matched, _, context) => createNodes[1](matched, options, context)] }), ...(createDependencies !== undefined && { createDependencies: (_, context) => createDependencies(options, context) }) }, name),
            ];
            const read = yield* attempt(() => retrieveProjectConfigurations({ specifiedPlugins, defaultPlugins: DEFAULT_PLUGINS }, this.root, readNxJsonFromDisk(this.root)));
            const { fileMap, rustReferences } = yield* Effect.promise(() => retrieveWorkspaceFiles(this.root, read.projectRootMap));
            const modules = join(this.root, 'node_modules');
            const installed = Record.fromEntries(
                globSync(['*/package.json', '@*/*/package.json'], { cwd: modules, followSymlinks: true }).flatMap((file) => {
                    const manifest = realpathSync(join(modules, file));
                    const { version } = decodeManifest(readJsonFile(manifest));
                    return version === undefined || NxWorkspace.isWorkspacePath(relative(this.root, manifest)) ? [] : [[NxWorkspace.normalizeRoot(dirname(file)), version] as const];
                }),
            );
            const { projectGraph, projectFileMapCache } = yield* attempt(() => buildProjectGraphUsingProjectFileMap(read.projects, { ...packageNodes(installed), ...read.externalNodes }, fileMap, rustReferences, (previous && this.#fileMaps.get(previous)) ?? null, specifiedPlugins, read.sourceMaps));
            this.#fileMaps.set(projectGraph, projectFileMapCache);
            return projectGraph;
        });
        return CaseScope.operate(this.#scope, () => Effect.runPromise(inferred));
    }

    static released(graph: ProjectGraph, versions: Record.ReadonlyRecord<string, string>): ProjectGraph {
        return { ...graph, externalNodes: { ...graph.externalNodes, ...packageNodes(versions) } };
    }

    static unportable(graph: ProjectGraph) {
        const paths = Record.values(graph.nodes).flatMap(({ name, data: { root, namedInputs, targets = {} } }) => [
            ...strings({ root, namedInputs }, name),
            ...Record.collect(targets, (target, { inputs, outputs, ...rest }) => [...strings({ inputs, outputs }, `${name}:${target}`), ...strings(rest, `${name}:${target}`).filter(({ field }) => field.endsWith('.cwd'))]).flat(),
        ]);
        return Array.match(paths, {
            onEmpty: () => {
                throw new Cause.NoSuchElementError('The graph holds no project to read paths from');
            },
            onNonEmpty: Array.filter(({ field, path }) => !field.endsWith('.runtime') && /\\|^!?(?:\/|[A-Za-z]:)/v.test(path)),
        });
    }

    // --- [TASKS]

    static outputs(task: Task) {
        return scheduled(task).task.outputs;
    }

    cached(task: Task) {
        return new Set(getFilesForOutputsBatch(this.root, [Workspace.outputs(task)]).flat());
    }

    hashed(task: Task, variables: NodeJS.ProcessEnv = process.env) {
        const { tasks, rows } = scheduled(task);
        return CaseScope.operate(this.#scope, () => this.#hash(task.graph, tasks, rows, variables)).then((hashes) => hashes.map(Struct.get('value')).join());
    }

    hashes<T>(plugin: Plugin<T>, task: Target, ...edits: readonly Parameters<Workspace['write']>[0][]) {
        return globalThis.Array.fromAsync([{}, ...edits], async (files) => this.hashed({ ...task, graph: await this.write(files).graph(plugin) }));
    }

    planned(task: Task) {
        const { target, id } = scheduled(task).task;
        const inspector = new HashPlanInspector(task.graph, this.root);
        return CaseScope.operate(this.#scope, () => inspector.init()).then(() => Option.getOrThrowWith(Record.get(inspector.inspectTaskInputs(target, {}, {}, false), id), () => new Cause.NoSuchElementError(`${id} has no hash plan`)));
    }

    context({ graph, project, target, configuration }: Task, taskGraph = target in (graph.nodes[project]?.data.targets ?? {}) ? createTaskGraph(graph, {}, [project], [target], configuration, {}) : undefined): ExecutorContext {
        return {
            root: this.root,
            cwd: this.root,
            isVerbose: false,
            projectName: project,
            targetName: target,
            ...(configuration !== undefined && { configurationName: configuration }),
            projectGraph: graph,
            ...(taskGraph !== undefined && { taskGraph }),
            projectsConfigurations: readProjectsConfigurationFromProjectGraph(graph),
            nxJsonConfiguration: readNxJsonFromDisk(this.root),
        };
    }

    targetOptions<S extends Schema.Constraint>(schema: S, task: Task) {
        const { target } = Array.headNonEmpty(scheduled(task).rows);
        const options: unknown = readTargetOptions(target, this.context({ ...task, target: target.target }));
        return Schema.decodeUnknownPromise(Schema.toEncoded(schema))(options);
    }

    execute<O, R>(executor: (options: O, context: ExecutorContext) => AsyncIterable<R>, task: Task, overrides?: object): Promise<R>;
    execute<O>(executor: (options: O, context: ExecutorContext) => Promise<{ readonly success: boolean }> | AsyncIterable<{ readonly success: boolean }>, task: Task, overrides?: object): Promise<{ readonly success: boolean }>;
    execute<O, R>(executor: (options: O, context: ExecutorContext) => Promise<R> | AsyncIterable<R>, task: Task, overrides: object = {}): Promise<R | { readonly success: boolean }> {
        return this.capture(async () => {
            const { tasks, rows } = scheduled(task);
            const stamped = await this.#stamp(task.graph, tasks, rows);
            const running = Array.map(rows, (row): Promise<R | { readonly success: boolean }> => {
                const { target } = row;
                const context = this.context({ ...task, target: target.target, configuration: target.configuration }, stamped);
                const options = { ...readTargetOptions<O & object>(target, context), ...overrides };
                const native = getExecutorNameForTask(row, task.graph) === 'nx:run-commands';
                const result = native
                    ? runCommands({ __unparsed__: [], ...options }, context)
                          .then((started) => started.getResults())
                          .then(({ code, terminalOutput }) => (code === 0 ? { success: true } : Promise.reject(new AggregateError([ProcessError.of({ _tag: 'Exited', code }, row.id, undefined, { stdout: terminalOutput, stderr: '' })], terminalOutput))))
                    : executor(options, context);
                return Symbol.asyncIterator in result ? getLastValueFromAsyncIterableIterator(result) : result;
            });
            const ended = await Promise.all(running);
            return ended.find((each) => Predicate.hasProperty(each, 'success') && !each.success) ?? Array.lastNonEmpty(ended);
        });
    }

    batch<R extends { readonly success: boolean }>(
        executor: (...args: Parameters<TaskGraphExecutor<object>>) => AsyncIterable<{ readonly task: string; readonly result: R }>,
        { graph, projects, target }: { readonly graph: ProjectGraph; readonly projects: Array.NonEmptyReadonlyArray<string>; readonly target: string },
        overrides: object = {},
    ) {
        const taskGraph = createTaskGraph(graph, {}, [...projects], [target], undefined, {});
        const baseContext = Struct.omit(this.context({ graph, project: Array.headNonEmpty(projects), target }, taskGraph), ['projectName', 'targetName']);
        const complete = async (tasks: TaskGraph): Promise<readonly (readonly [string, R])[]> => {
            const stamped = await this.#stamp(graph, tasks, Record.values(tasks.tasks));
            const context = { ...baseContext, taskGraph: stamped };
            const options = Record.map(stamped.tasks, (each) => ({ ...readTargetOptions<object>(each.target, { ...context, projectName: each.target.project }), ...overrides }));
            const results = await globalThis.Array.fromAsync(executor(stamped, options, {}, context), ({ task, result }): readonly [string, R] => [task, result]);
            const [passed, failed] = Array.partition(results, ([task, { success }]) => (success ? Result.succeed(task) : Result.fail(task)));
            const dependents = calculateReverseDeps(stamped);
            const left = removeTasksFromTaskGraph(stamped, [...passed, ...Traversal.from(failed, (task) => dependents[task] ?? [])]);
            return results.length === 0 || Record.isEmptyRecord(left.tasks) ? results : [...results, ...(await complete(left))];
        };
        return this.capture(() => complete(taskGraph)).then(Record.fromEntries);
    }

    async #hash(graph: ProjectGraph, tasks: TaskGraph, rows: readonly TaskGraph['tasks'][string][], variables: NodeJS.ProcessEnv = process.env) {
        const { externalReferences } = await getNxWorkspaceFilesFromContext(this.root, Object.fromEntries(createProjectRootMappings(graph.nodes)), false);
        const hasher = new InProcessTaskHasher(graph, readNxJsonFromDisk(this.root), externalReferences ?? null, {});
        return hasher.hashTasks(
            [...rows],
            tasks,
            Record.fromIterableWith(rows, ({ id }) => [id, variables]),
            this.root,
        );
    }

    #stamp(graph: ProjectGraph, tasks: TaskGraph, rows: readonly TaskGraph['tasks'][string][]) {
        const unstamped = rows.filter(({ target }) => {
            const launch: unknown = graph.nodes[target.project]?.data.targets?.[target.target]?.metadata?.['launch'];
            return Predicate.hasProperty(launch, 'randomSeed') && !Predicate.hasProperty(launch, 'freshSeed');
        });
        return Array.match(unstamped, {
            onEmpty: () => Promise.resolve(tasks),
            onNonEmpty: (items) =>
                this.#hash(graph, tasks, items).then((hashes) => {
                    const stamped = Record.fromIterableWith(Array.zip(items, hashes), ([{ id }, { value, details }]) => [id, { hash: value, hashDetails: details }]);
                    return { ...tasks, tasks: Record.map(tasks.tasks, (entry, id) => ({ ...entry, ...stamped[id] })) };
                }),
        });
    }

    // --- [RELEASE]

    static versionActions<A extends VersionActions>(
        Actions: new (...args: ConstructorParameters<typeof VersionActions>) => A,
        { tree, graph, project, release = { projects: [project], projectsRelationship: 'independent' } }: { readonly tree: Tree; readonly graph: ProjectGraph; readonly project: string; readonly release?: NxJsonConfiguration['release'] | undefined },
    ) {
        return Effect.gen(function* () {
            const { nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(graph, {}, release));
            const [node, [name, group]] = yield* Effect.fromOption(Option.all([Record.get(graph.nodes, project), Record.findFirst(nxReleaseConfig?.groups ?? {}, ({ projects }) => projects.includes(project))]), () => new Cause.NoSuchElementError(`${project} is no project of one release group`));
            const actions = new Actions({ ...Struct.omit(group, ['docker']), name, resolvedVersionPlans: false }, node, { ...group.version, versionActionsOptions: node.data.release?.version?.versionActionsOptions ?? group.version.versionActionsOptions, manifestRootsToUpdate: [], dockerOptions: {} });
            yield* Effect.promise(() => actions.init(tree));
            return actions;
        }).pipe(Effect.runPromise);
    }

    static manifest(Actions: Parameters<typeof Workspace.versionActions>[0], project: ProjectGraph['nodes'][string], manifest: string) {
        const file = posix.join(project.data.root, manifest);
        return async (text?: string, graph?: ProjectGraph) => {
            const tree = createTreeWithEmptyWorkspace();
            Array.fromNullishOr(text).forEach((content) => tree.write(file, content));
            const actions = await Workspace.versionActions(Actions, { tree, graph: graph ?? { nodes: { [project.name]: project }, dependencies: {} }, project: project.name });
            const update = async (version: string) => {
                await actions.updateProjectVersion(tree, version);
                return [tree.read(file, 'utf-8'), await actions.readCurrentVersionFromSourceManifest(tree)] as const;
            };
            return { tree, file, actions, update };
        };
    }

    // --- [FIXTURES]

    static readonly #file = new Workspace();

    static {
        CaseScope.enter(Workspace.#file.root, Workspace.#file.#environment);
        afterAll(() => Workspace.#file[Symbol.dispose]());
    }

    static readonly it = test
        .extend('workspace', ({ onTestFinished }) => {
            const workspace = new Workspace();
            onTestFinished(() => workspace[Symbol.dispose]());
            CaseScope.enter(workspace.root, workspace.#environment);
            return workspace;
        })
        .extend('fileWorkspace', { scope: 'file' }, () => Workspace.#file)
        .extend('scratch', () => (prefix: string) => mkdtempSync(join(tmpdir(), prefix)))
        .extend('counter', ({ scratch }) => {
            const file = join(scratch('config-'), 'loads');
            return { source: `process.getBuiltinModule('node:fs').appendFileSync(${Formatter.formatJson(file)}, '+');\n`, loads: () => statSync(file, { throwIfNoEntry: false })?.size ?? 0 };
        });

    // --- [CLEANUP]

    [Symbol.dispose]() {
        this.#folders.dispose();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFailure = Schema.decodeUnknownOption(Schema.Struct({ ...Failure.fields, errors: Failure.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) }));
const decodeManifest = Schema.decodeUnknownSync(Schema.Struct({ name: Schema.String, version: Schema.optionalKey(Schema.String), bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])) }));
const isExit = Schema.is(ProcessError);

const packageNodes = (versions: Record.ReadonlyRecord<string, string>): NonNullable<ProjectGraph['externalNodes']> =>
    Record.mapEntries(versions, (version, packageName) => {
        const name = `npm:${packageName}`;
        return [name, { type: 'npm', name, data: { packageName, version } }];
    });

const scheduled = ({ graph, project, target, configuration }: Task) => {
    const tasks = createTaskGraph(graph, {}, [project], [target], configuration, {});
    const own = Record.values(tasks.tasks).filter((each) => each.target.project === project);
    const task = Option.getOrThrowWith(
        Array.findFirst(own, (each) => each.target.target === target),
        () => new Cause.NoSuchElementError(`${project} has no task ${target} in the task graph`),
    );
    const rows = own.filter((each) => each.target.target.startsWith(`${target}--`));
    return { tasks, task, rows: Array.isReadonlyArrayNonEmpty(rows) ? rows : Array.of(task) };
};

const strings = (value: unknown, field: string): readonly { readonly field: string; readonly path: string }[] => (Predicate.isObjectOrArray(value) ? Object.entries(value).flatMap(([key, each]) => strings(each, `${field}.${key}`)) : [value].filter(Predicate.isString).map((path) => ({ field, path })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const packages = Record.fromEntries(
    [NxWorkspace.ownManifest.name, ...(readNxJsonFromDisk(workspaceRoot).plugins ?? []).map((entry) => (Predicate.isString(entry) ? entry : entry.plugin))].flatMap((name) =>
        Array.fromNullishOr(NxWorkspace.findManifest(name, join(workspaceRoot, 'package.json')))
            .map((manifest) => ({ manifest, root: relative(workspaceRoot, dirname(realpathSync(manifest))) }))
            .filter(({ root }) => NxWorkspace.isWorkspacePath(root))
            .map(({ manifest, root }) => [name, { root, metadata: getMetadataFromPackageJson(readJsonFile(manifest), true) }] as const),
    ),
);

resolveImplementation('./dist/executors/run/executor', dirname(fileURLToPath(import.meta.resolve('@rasm/nx/package.json'))), NxWorkspace.ownManifest.name, packages);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workspace };
