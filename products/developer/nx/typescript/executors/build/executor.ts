import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { dirname, join, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { normalizePath, type Task, type TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createProjectRootMappings, findProjectForPath } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import type { API, formatDiagnostics, sortAndDeduplicateDiagnostics } from '@typescript/native/async';
import { Array, Cause, Clock, Deferred, Effect, FileSystem, Function, Option, Record, Schema, Semaphore, Stream, Struct } from 'effect';
import { InProcessTaskHasher } from 'nx/src/hasher/task-hasher';
import { DbCache } from 'nx/src/tasks-runner/cache';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

// --- [VALUES] --------------------------------------------------------------------------

const DECLARATION = /\.d\.(?:[cm]?ts|[^.\/]+\.ts)$/v;
const SCRIPT = /\.[cm]?[jt]sx?$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    }).annotate({ description: 'Checks the files of each batched project under every runtime whose config lists them, in one compiler process, leaving out dependents of projects whose declarations stay the same' }),
    (tasks, { root, projectGraph, taskGraph, nxJsonConfiguration }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { compiler, solution } = (yield* Effect.fromOption(Array.head(tasks))).options;
            const library = yield* Effect.tryPromise({
                try: (): Promise<{ readonly API: typeof API; readonly formatDiagnostics: typeof formatDiagnostics; readonly sortAndDeduplicateDiagnostics: typeof sortAndDeduplicateDiagnostics }> => import(pathToFileURL(createRequire(join(root, 'package.json')).resolve(`${compiler}/async`)).href),
                catch: (cause) => new Cause.UnknownError(cause, `${compiler}/async does not load from ${root}`),
            });
            const api = yield* Effect.acquireDisposable(Effect.sync(() => new library.API({ cwd: root })));
            const programs = yield* readPrograms(api, resolve(root, solution));
            const programAt = Record.fromIterableBy(programs, Struct.get('path'));
            const reachedBy = Record.map(programAt, ({ path }) => Reach.from([path], (at) => programAt[at]?.references ?? []).flatMap((at) => Array.fromNullishOr(programAt[at])));
            const roots = createProjectRootMappings(Record.filter(projectGraph.nodes, ({ data }) => data.metadata?.technologies?.includes('typescript') === true));
            const runtimes = programs.map(({ path, files, options, references }) => ({
                path,
                references,
                byOwner: Map.groupBy(files, (file) => findProjectForPath(normalizePath(relative(root, file)), roots)),
                shared: { compilerOptions: { ...Struct.omit(options, ['declarationDir', 'outDir', 'plugins']), Effect: undefined, checkers: 1, rootDir: root }, options: { projectReferences: references.map((at) => ({ path: at })) } },
            }));

            const graphs = Record.map(Array.groupBy(tasks, Struct.get('target')), (held, target) =>
                createTaskGraph(
                    projectGraph,
                    {},
                    held.map(({ project }) => project.name),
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
                    const dependencies = new Set(Reach.from([project.name], (name) => (projectGraph.dependencies[name] ?? []).map(Struct.get('target'))));
                    const compiled = runtimes.flatMap(({ path, references, byOwner, shared: { compilerOptions } }) => {
                        const files = byOwner.get(project.name) ?? [];
                        const sources = files.filter((file) => SCRIPT.test(file) && !DECLARATION.test(file));
                        const outside = references.filter((at) => !(reachedBy[at] ?? []).some((program) => sources.some((file) => program.files.has(file))));
                        const ambient = dependencies.values().flatMap((name) => (name === project.name ? [] : (byOwner.get(name) ?? []).filter((file) => DECLARATION.test(file))));
                        return sources.length === 0 ? [] : [{ path, sources, rootFiles: [...files, ...ambient], compilerOptions, options: { projectReferences: outside.map((at) => ({ path: at })) } }];
                    });
                    return { ...stated, task, graph, compiled, published: yield* Deferred.make<boolean>() };
                }),
            );
            const plannedAt = new Map(planned.map((plan) => [plan.id, plan]));

            const rootFiles = Record.map(Array.groupBy(planned.flatMap(Struct.get('compiled')), Struct.get('path')), (compiled) => Array.dedupe(compiled.flatMap(Struct.get('rootFiles'))));
            yield* Effect.acquireDisposable(ask('the files of the batch', () => api.createSnapshot({ createPrograms: runtimes.flatMap(({ path, shared }) => Array.fromNullishOr(rootFiles[path]).map((files) => ({ rootFiles: files, ...shared }))) })));

            const compile = Effect.fnUntraced(function* ({ sources, rootFiles: files, compilerOptions, options }: (typeof planned)[number]['compiled'][number], emitDeclarationOnly: boolean) {
                const program = yield* Effect.acquireDisposable(ask(sources[0] ?? '', () => api.createProgram(files, compilerOptions, options)));
                const request = <A>(requests: readonly (() => Promise<A>)[]) => Effect.forEach(requests, (send) => ask(sources[0] ?? '', send), { concurrency: 'unbounded' });
                const diagnostics = yield* request([() => program.getProgramDiagnostics(), () => program.getGlobalDiagnostics(), () => program.getSyntacticDiagnostics(sources), () => program.getSemanticDiagnostics(sources)]);
                const emitted = yield* request([() => program.getDeclarationEmit(sources), ...(emitDeclarationOnly ? [] : [() => program.getJavaScriptEmit(sources)])]);
                return { diagnostics: [...diagnostics.flat(), ...emitted.flatMap(Struct.get('diagnostics'))], outputs: emitted.flatMap(({ outputFiles }) => [...outputFiles]) };
            }, Effect.scoped);
            const compileProject = Effect.fnUntraced(function* ({ project, compiled, options: { outDir, emitDeclarationOnly } }: (typeof planned)[number]) {
                const results = yield* Effect.forEach(compiled, (program) => compile(program, emitDeclarationOnly));
                const terminalOutput = library.formatDiagnostics(library.sortAndDeduplicateDiagnostics(results.flatMap(Struct.get('diagnostics'))), api);
                const staged = yield* fs.makeTempDirectoryScoped();
                yield* Effect.forEach(
                    new Map(results.flatMap(Struct.get('outputs'))),
                    ([file, { text }]) => {
                        const at = join(staged, relative(resolve(root, project.data.root), file));
                        return fs.makeDirectory(dirname(at), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(at, text)));
                    },
                    { concurrency: 'unbounded', discard: true },
                );
                yield* terminalOutput === '' ? install([[staged, resolve(root, outDir)]]) : Effect.void;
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
