import { availableParallelism } from 'node:os';
import { dirname, join, relative, resolve } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { type BatchExecutorTaskResult, createProjectRootMappings, findProjectForPath } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { Generator } from '@rasm/nx/generator';
import { Reach } from '@rasm/nx/reach';
import { Array, Cause, Clock, Deferred, Effect, FileSystem, Formatter, Function, Option, Order, Record, Result, Schema, Semaphore, Stream, Struct } from 'effect';

import { openSolution } from '#/programs';

// --- [VALUES] --------------------------------------------------------------------------

const DECLARATION = /\.d\.(?:[cm]?ts|[^.\/]+\.ts)$/v;
const SCRIPT = /\.[cm]?[jt]sx?$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEmit = Schema.decodeUnknownOption(Schema.Struct({ outDir: Schema.String }));
const ask = <A>(subject: string, request: () => Promise<A>) => Effect.tryPromise({ try: request, catch: (cause) => new Cause.UnknownError(cause, `the compiler refused ${subject}`) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor.batch(
    Schema.Struct({
        compiler: executor.defaulted(Schema.NonEmptyString, 'typescript', 'Package whose async API compiles'),
        solution: executor.defaulted(Schema.NonEmptyString, 'tsconfig.json', 'Workspace-relative config whose references name one program per runtime'),
        outDir: Schema.NonEmptyString.annotate({ description: 'Workspace-relative folder the output of the project replaces once no diagnostic is left' }),
        emitDeclarationOnly: executor.defaulted(Schema.Boolean, false, 'Writes the declarations dependents are hashed by, and no JavaScript'),
    }).annotate({ description: 'Checks the files of each batched project under every runtime whose config lists them, sharing a compiler process per solution and compiler and reading dependencies through their declarations' }),
    (batch, { root, projectGraph, taskGraph }) => {
        const requested = new Map(batch.map((task) => [task.project.name, task.options]));
        const pending = new Map(batch.map(({ id }) => [id, Deferred.makeUnsafe<boolean>()]));
        const slots = Semaphore.makeUnsafe(availableParallelism());
        const groups = Map.groupBy(batch, ({ options }) => Formatter.formatJson(Struct.pick(options, ['compiler', 'solution'])));
        return Stream.fromIterable(groups.values()).pipe(
            Stream.flatMap(
                (tasks) =>
                    Effect.gen(function* () {
                        const fs = yield* FileSystem.FileSystem;
                        const first = yield* Effect.fromOption(Array.head(tasks));
                        const { compiler, solution } = first.options;
                        const { api, library, programs } = yield* openSolution(root, compiler, solution, false);
                        const programAt = Record.fromIterableBy(programs, Struct.get('path'));
                        const reached = Record.map(programAt, (_, path) => new Set(Reach.from([path], (from) => programAt[from]?.references ?? [])));
                        const typed = Record.filter(projectGraph.nodes, ({ data }) => data.metadata?.technologies?.includes('typescript') === true);
                        const roots = createProjectRootMappings(typed);
                        const needed = new Set(
                            Reach.from(
                                tasks.map(({ project }) => project.name),
                                (name) => (projectGraph.dependencies[name] ?? []).map(Struct.get('target')),
                            ),
                        );
                        const runtimes = programs.map(({ path, files, options, references }) => ({
                            path,
                            depth: reached[path]?.size ?? 0,
                            references: new Set<string>(references),
                            byOwner: Map.groupBy(
                                files.values().filter((file) => SCRIPT.test(file)),
                                (file) => findProjectForPath(normalizePath(relative(root, file)), roots) ?? '',
                            ),
                            compilerOptions: { ...Struct.omit(options, ['declarationDir', 'outDir', 'plugins']), Effect: undefined, checkers: 1, disableSourceOfProjectReferenceRedirect: true, rootDir: root },
                        }));
                        const packages = Record.map(
                            Record.filter(typed, (_, name) => needed.has(name)),
                            ({ data }, name) =>
                                runtimes.map(({ byOwner, ...runtime }) => {
                                    const [ambient, sources] = Array.partition(byOwner.get(name) ?? [], (file) => (DECLARATION.test(file) ? Result.succeed(file) : Result.fail(file)));
                                    return { ...runtime, sources, sourceSet: new Set(sources), ambient, config: join(root, '.nx', data.root, relative(root, runtime.path)), selected: requested.get(name), home: resolve(root, data.root), targets: Record.values(data.targets ?? {}) };
                                }),
                        );
                        const configs = Record.values(packages)
                            .flat()
                            .flatMap(({ config, home, sources, targets, selected }) =>
                                Array.take(selected === undefined ? targets.flatMap(({ executor: name, options }) => (name === first.project.data.targets?.[first.target]?.executor ? Option.toArray(decodeEmit(options)) : [])) : [selected], sources.length === 0 ? 0 : 1).map(
                                    ({ outDir }) => [config, Formatter.formatJson({ compilerOptions: { composite: true, rootDir: home, outDir: resolve(root, outDir) }, files: sources })] as const,
                                ),
                            );
                        const activeRuntimes = new Set(tasks.flatMap(({ project }) => (packages[project.name] ?? []).flatMap(({ path, sources }) => (sources.length > 0 ? [path] : []))));
                        const base = yield* Effect.acquireDisposable(
                            ask('the packages of the workspace', () => api.createSnapshot({ fileSystem: { kind: 'layer', files: Object.fromEntries(configs) }, createPrograms: runtimes.flatMap(({ path, compilerOptions }) => (activeRuntimes.has(path) ? [{ rootFiles: [], compilerOptions }] : [])) })),
                        );

                        const planned = yield* Effect.forEach(
                            tasks,
                            Effect.fnUntraced(function* (stated) {
                                const { project } = stated;
                                const own = Array.sortWith(
                                    (packages[project.name] ?? []).filter(({ sources }) => sources.length > 0),
                                    Struct.get('depth'),
                                    Order.Number,
                                );
                                const dependencies = Reach.from([project.name], (name) => (projectGraph.dependencies[name] ?? []).map(Struct.get('target'))).flatMap((name) => (name === project.name ? [] : (packages[name] ?? [])));
                                const [, compiled] = Array.mapAccum(own, new Set<string>(), (earlier, { path, sources, sourceSet, ambient, references, compilerOptions }) => {
                                    const referenced = own.filter((other) => references.has(other.path) && sourceSet.isDisjointFrom(other.sourceSet));
                                    return [
                                        earlier.union(sourceSet),
                                        {
                                            path,
                                            sources,
                                            emitted: sources.filter((file) => relative(join(root, project.data.root), file) !== Generator.file && !earlier.has(file)),
                                            program: {
                                                rootFiles: [...sources, ...ambient, ...dependencies.flatMap((other) => (other.path === path ? other.ambient : []))],
                                                compilerOptions,
                                                options: { projectReferences: [...referenced, ...dependencies.filter((other) => other.sources.length > 0 && reached[path]?.has(other.path) === true)].map(({ config }) => ({ path: config })) },
                                            },
                                        },
                                    ];
                                });
                                return { ...stated, compiled, published: yield* Effect.fromNullishOr(pending.get(stated.id)) };
                            }),
                        );

                        const compile = Effect.fnUntraced(function* ({ sources, emitted, program: stated }: (typeof planned)[number]['compiled'][number], folder: string, written: ReadonlyMap<string, string>, emitDeclarationOnly: boolean) {
                            const snapshot = yield* Effect.acquireDisposable(ask(sources[0] ?? '', () => api.createSnapshot({ fileSystem: { kind: 'snapshot', snapshot: base.id, files: {}, fileSystem: { kind: 'layer', files: Object.fromEntries(written), removedPaths: [folder] } }, createPrograms: [stated] })));
                            const [program] = snapshot.operation.createdPrograms;
                            const request = <A>(requests: readonly (() => Promise<A>)[]) => Effect.forEach(requests, (send) => ask(sources[0] ?? '', send), { concurrency: 'unbounded' });
                            const [diagnostics, emits] = yield* Effect.all(
                                [
                                    request([() => program.getProgramDiagnostics(), () => program.getGlobalDiagnostics(), () => program.getSyntacticDiagnostics(sources), () => program.getSemanticDiagnostics(sources)]),
                                    request(emitted.length === 0 ? [] : [() => program.getDeclarationEmit(emitted), ...(emitDeclarationOnly ? [] : [() => program.getJavaScriptEmit(emitted)])]),
                                ],
                                { concurrency: 'unbounded' },
                            );
                            return { diagnostics: [...diagnostics.flat(), ...emits.flatMap(Struct.get('diagnostics'))], outputs: emits.flatMap(({ outputFiles }) => [...outputFiles]) };
                        }, Effect.scoped);
                        const compileProject = Effect.fnUntraced(function* ({ project, compiled, options: { outDir, emitDeclarationOnly } }: (typeof planned)[number]) {
                            const folder = resolve(root, outDir);
                            const results = yield* Effect.reduce(
                                compiled,
                                () => ({ diagnostics: [...new Set([resolve(root, solution), ...compiled.map(Struct.get('path'))])].flatMap((path) => programAt[path]?.errors ?? []), written: new Map<string, string>() }),
                                Effect.fnUntraced(function* ({ diagnostics, written }, program) {
                                    const next = yield* compile(program, folder, written, emitDeclarationOnly);
                                    return { diagnostics: [...diagnostics, ...next.diagnostics], written: new Map([...written, ...next.outputs.map(([file, { text }]) => [join(folder, relative(resolve(root, project.data.root), file)), text] as const)]) };
                                }),
                            );
                            const terminalOutput = library.formatDiagnostics(library.sortAndDeduplicateDiagnostics(results.diagnostics), api);
                            yield* terminalOutput === ''
                                ? Effect.gen(function* () {
                                      const staged = yield* fs.makeTempDirectoryScoped();
                                      const outputs = [...results.written].map(([file, text]) => [join(staged, relative(folder, file)), text] as const);
                                      yield* Effect.forEach(Array.dedupe(outputs.map(([at]) => dirname(at))), (dir) => fs.makeDirectory(dir, { recursive: true }), { concurrency: 'unbounded', discard: true });
                                      yield* Effect.forEach(outputs, ([at, text]) => fs.writeFileString(at, text), { concurrency: 'unbounded', discard: true });
                                      yield* install([[staged, folder]]);
                                  })
                                : Effect.void;
                            return { success: terminalOutput === '', terminalOutput };
                        }, Effect.scoped);

                        return Stream.fromIterable(planned).pipe(
                            Stream.mapEffect(
                                Effect.fnUntraced(function* (plan) {
                                    const { id, published } = plan;
                                    const verified = yield* Effect.forEach(
                                        (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(pending.get(dependency.id))),
                                        (held) => Deferred.await(held),
                                        { concurrency: 'unbounded' },
                                    );
                                    const run = Effect.gen(function* () {
                                        const startTime = yield* Clock.currentTimeMillis;
                                        const outcome = yield* compileProject(plan);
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
                { concurrency: 'unbounded' },
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
