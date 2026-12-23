import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { basename, dirname, join, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { normalizePath, type Task, type TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createProjectRootMappings, findProjectForPath } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { Generator } from '@rasm/nx/generator';
import { Reach } from '@rasm/nx/reach';
import type { API, Diagnostic, formatDiagnostics, sortAndDeduplicateDiagnostics } from '@typescript/native/async';
import { Array, Cause, Clock, Deferred, Effect, FileSystem, Formatter, Function, Option, Order, Record, Result, Schema, Semaphore, Stream, Struct } from 'effect';
import { InProcessTaskHasher } from 'nx/src/hasher/task-hasher';
import { DbCache } from 'nx/src/tasks-runner/cache';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

// --- [VALUES] --------------------------------------------------------------------------

const DECLARATION = /\.d\.(?:[cm]?ts|[^.\/]+\.ts)$/v;
const SCRIPT = /\.[cm]?[jt]sx?$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEmit = Schema.decodeUnknownOption(Schema.Struct({ outDir: Schema.String }));
const ask = <A>(subject: string, request: () => Promise<A>) => Effect.tryPromise({ try: request, catch: (cause) => new Cause.UnknownError(cause, `the compiler refused ${subject}`) });

const readPrograms = Effect.fnUntraced(function* (api: API, solution: string) {
    const waves = Stream.paginate({ paths: [solution], seen: new Set([solution]) }, ({ paths, seen }) =>
        Effect.map(
            Effect.forEach(
                paths,
                (path) =>
                    Effect.map(
                        ask(path, () => api.parseConfigFile(path)),
                        ({ fileNames, options, projectReferences = [] }) => ({ path, files: new Set<string>(fileNames), options, references: projectReferences.map(Struct.get('path')) }),
                    ),
                { concurrency: 'unbounded' },
            ),
            (programs) => {
                const next = Array.dedupe(programs.flatMap(Struct.get('references'))).filter((path) => !seen.has(path));
                return [programs, Option.liftPredicate({ paths: next, seen: seen.union(new Set(next)) }, () => Array.isReadonlyArrayNonEmpty(next))] as const;
            },
        ),
    );
    return yield* Stream.runCollect(waves);
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor.batch(
    Schema.Struct({
        compiler: executor.defaulted(Schema.NonEmptyString, 'typescript', 'Package whose async API compiles'),
        solution: executor.defaulted(Schema.NonEmptyString, 'tsconfig.json', 'Workspace-relative config whose references name one program per runtime'),
        outDir: Schema.NonEmptyString.annotate({ description: 'Workspace-relative folder the output of the project replaces once no diagnostic is left' }),
        emitDeclarationOnly: executor.defaulted(Schema.Boolean, false, 'Writes the declarations dependents are hashed by, and no JavaScript'),
    }).annotate({ description: 'Checks the files of each batched project under every runtime whose config lists them, in one compiler process reading the declarations of its dependencies, and restores a project from the cache where those stay the same' }),
    (tasks, { root, projectGraph, taskGraph, nxJsonConfiguration }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const first = yield* Effect.fromOption(Array.head(tasks));
            const { compiler, solution } = first.options;
            const library = yield* Effect.tryPromise({
                try: (): Promise<{ readonly API: typeof API; readonly formatDiagnostics: typeof formatDiagnostics; readonly sortAndDeduplicateDiagnostics: typeof sortAndDeduplicateDiagnostics }> => import(pathToFileURL(createRequire(join(root, 'package.json')).resolve(`${compiler}/async`)).href),
                catch: (cause) => new Cause.UnknownError(cause, `${compiler}/async does not load from ${root}`),
            });
            const api = yield* Effect.acquireDisposable(Effect.sync(() => new library.API({ cwd: root })));
            const programs = yield* readPrograms(api, resolve(root, solution));
            const programAt = Record.fromIterableBy(programs, Struct.get('path'));
            const typed = Record.filter(projectGraph.nodes, ({ data }) => data.metadata?.technologies?.includes('typescript') === true);
            const roots = createProjectRootMappings(typed);
            const runtimes = programs.map(({ path, files, options, references }) => ({
                name: basename(path),
                depth: Reach.from([path], (from) => programAt[from]?.references ?? []).length,
                references: references.map((at) => ({ name: basename(at), reached: Reach.from([at], (from) => programAt[from]?.references ?? []).map((from) => basename(from)) })),
                byOwner: Map.groupBy(
                    files.values().filter((file) => SCRIPT.test(file)),
                    (file) => findProjectForPath(normalizePath(relative(root, file)), roots) ?? '',
                ),
                compilerOptions: { ...Struct.omit(options, ['declarationDir', 'outDir', 'plugins']), Effect: undefined, checkers: 1, disableSourceOfProjectReferenceRedirect: true, rootDir: root },
            }));
            const packages = Record.map(typed, ({ data }, name) =>
                runtimes.map(({ byOwner, ...runtime }) => {
                    const [ambient, sources] = Array.partition(byOwner.get(name) ?? [], (file) => (DECLARATION.test(file) ? Result.succeed(file) : Result.fail(file)));
                    return { ...runtime, sources, ambient, config: join(root, data.root, runtime.name), home: resolve(root, data.root), targets: Record.values(data.targets ?? {}) };
                }),
            );
            const configs = Record.values(packages)
                .flat()
                .flatMap(({ config, home, sources, targets }) =>
                    Array.take(
                        targets.flatMap(({ executor: name, options }) => (name === first.project.data.targets?.[first.target]?.executor ? Option.toArray(decodeEmit(options)) : [])),
                        sources.length === 0 ? 0 : 1,
                    ).map(({ outDir }) => [config, Formatter.formatJson({ compilerOptions: { composite: true, rootDir: home, outDir: resolve(root, outDir) }, files: sources })] as const),
                );
            const base = yield* Effect.acquireDisposable(ask('the packages of the workspace', () => api.createSnapshot({ fileSystem: { kind: 'layer', files: Object.fromEntries(configs) }, createPrograms: runtimes.map(({ compilerOptions }) => ({ rootFiles: [], compilerOptions })) })));

            const graphs = Record.map(Array.groupBy(tasks, Struct.get('target')), (members, target) =>
                createTaskGraph(
                    projectGraph,
                    {},
                    members.map(({ project }) => project.name),
                    [target],
                    undefined,
                    {},
                ),
            );
            const planned = yield* Effect.forEach(
                tasks,
                Effect.fnUntraced(function* (stated) {
                    const { id, project, target } = stated;
                    const graph = yield* Effect.fromNullishOr(graphs[target]);
                    const task = yield* Effect.fromNullishOr(taskGraph?.tasks[id] ?? graph.tasks[id]);
                    const own = Array.sortWith(
                        (packages[project.name] ?? []).filter(({ sources }) => sources.length > 0),
                        Struct.get('depth'),
                        Order.Number,
                    );
                    const dependencies = Reach.from([project.name], (name) => (projectGraph.dependencies[name] ?? []).map(Struct.get('target'))).flatMap((name) => (name === project.name ? [] : (packages[name] ?? [])));
                    const compiled = own.map(({ name, sources, ambient, references, compilerOptions }) => {
                        const reaches = new Set(references.flatMap((reference) => (own.some((other) => reference.reached.includes(other.name) && other.sources.some((file) => sources.includes(file))) ? [] : [reference.name])));
                        return {
                            sources,
                            emitted: sources.filter((file) => relative(join(root, project.data.root), file) !== Generator.file),
                            program: {
                                rootFiles: [...sources, ...ambient, ...dependencies.flatMap((other) => (other.name === name ? other.ambient : []))],
                                compilerOptions,
                                options: { projectReferences: [...own.filter((other) => reaches.has(other.name)), ...dependencies.filter((other) => other.sources.length > 0)].map(({ config }) => ({ path: config })) },
                            },
                        };
                    });
                    return { ...stated, task, graph, compiled, published: yield* Deferred.make<boolean>() };
                }),
            );
            const plannedAt = new Map(planned.map((plan) => [plan.id, plan]));

            const compile = Effect.fnUntraced(function* ({ sources, emitted, program: stated }: (typeof planned)[number]['compiled'][number], folder: string, written: ReadonlyMap<string, string>, emitDeclarationOnly: boolean) {
                const snapshot = yield* Effect.acquireDisposable(ask(sources[0] ?? '', () => api.createSnapshot({ fileSystem: { kind: 'snapshot', snapshot: base.id, files: {}, fileSystem: { kind: 'layer', files: Object.fromEntries(written), removedPaths: [folder] } }, createPrograms: [stated] })));
                const [program] = snapshot.operation.createdPrograms;
                const request = <A>(requests: readonly (() => Promise<A>)[]) => Effect.forEach(requests, (send) => ask(sources[0] ?? '', send), { concurrency: 'unbounded' });
                const diagnostics = yield* request([() => program.getProgramDiagnostics(), () => program.getGlobalDiagnostics(), () => program.getSyntacticDiagnostics(sources), () => program.getSemanticDiagnostics(sources)]);
                const emits = yield* request([() => program.getDeclarationEmit(emitted), ...(emitDeclarationOnly ? [] : [() => program.getJavaScriptEmit(emitted)])]);
                return { diagnostics: [...diagnostics.flat(), ...emits.flatMap(Struct.get('diagnostics'))], outputs: emits.flatMap(({ outputFiles }) => [...outputFiles]) };
            }, Effect.scoped);
            const compileProject = Effect.fnUntraced(function* ({ project, compiled, options: { outDir, emitDeclarationOnly } }: (typeof planned)[number]) {
                const folder = resolve(root, outDir);
                const results = yield* Effect.reduce(
                    compiled,
                    () => ({ diagnostics: Array.empty<Diagnostic>(), written: new Map<string, string>() }),
                    Effect.fnUntraced(function* ({ diagnostics, written }, program) {
                        const next = yield* compile(program, folder, written, emitDeclarationOnly);
                        return { diagnostics: [...diagnostics, ...next.diagnostics], written: new Map([...written, ...next.outputs.map(([file, { text }]) => [join(folder, relative(resolve(root, project.data.root), file)), text] as const)]) };
                    }),
                );
                const terminalOutput = library.formatDiagnostics(library.sortAndDeduplicateDiagnostics(results.diagnostics), api);
                const staged = yield* fs.makeTempDirectoryScoped();
                yield* Effect.forEach(
                    results.written,
                    ([file, text]) => {
                        const at = join(staged, relative(folder, file));
                        return fs.makeDirectory(dirname(at), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(at, text)));
                    },
                    { concurrency: 'unbounded', discard: true },
                );
                yield* terminalOutput === '' ? install([[staged, folder]]) : Effect.void;
                return { success: terminalOutput === '', terminalOutput };
            }, Effect.scoped);

            const cache = new DbCache({ nxCloudRemoteCache: null });
            const hasher = yield* Effect.promise(() => getNxWorkspaceFilesFromContext(root, Object.fromEntries(createProjectRootMappings(projectGraph.nodes)), false)).pipe(
                Effect.map(({ externalReferences }) => new InProcessTaskHasher(projectGraph, nxJsonConfiguration, externalReferences ?? null, {})),
                Effect.cached,
            );
            const restore = Effect.fnUntraced(function* (task: Task, graph: TaskGraph) {
                const { value } = yield* Effect.flatMap(hasher, (held) => Effect.promise(() => held.hashTask(task, graph, process.env)));
                const found = yield* Effect.promise(() => cache.get({ ...task, hash: value }));
                return found?.code === 0
                    ? yield* Effect.as(
                          Effect.promise(() => cache.copyFilesFromCache(value, found, task.outputs)),
                          [{ success: true, terminalOutput: found.terminalOutput }],
                      )
                    : [];
            });

            const slots = yield* Semaphore.make(availableParallelism());
            return Stream.fromIterable(planned).pipe(
                Stream.mapEffect(
                    Effect.fnUntraced(function* (plan) {
                        const { id, task, graph, published } = plan;
                        const upstream = (graph.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(plannedAt.get(dependency.id)));
                        const verified = yield* Effect.forEach(upstream, (held) => Deferred.await(held.published), { concurrency: 'unbounded' });
                        const run = Effect.gen(function* () {
                            const startTime = yield* Clock.currentTimeMillis;
                            const [restored] = upstream.length === 0 || process.env['NX_SKIP_NX_CACHE'] === 'true' ? [] : yield* restore(task, graph);
                            const outcome = restored ?? (yield* compileProject(plan));
                            const endTime = yield* Clock.currentTimeMillis;
                            return [{ task: id, result: { ...outcome, startTime, endTime } } satisfies BatchExecutorTaskResult];
                        });
                        const results = verified.every(Function.identity) ? yield* slots.withPermit(run) : [];
                        yield* Deferred.succeed(
                            published,
                            results.some(({ result }) => result.success),
                        );
                        return results;
                    }),
                    { concurrency: 'unbounded', unordered: true },
                ),
                Stream.flattenIterable,
            );
        }).pipe(Stream.unwrap),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
