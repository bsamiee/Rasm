import { basename, dirname, join, relative, resolve } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { type BatchExecutorTaskResult, createProjectRootMappings, findProjectForPath } from '@nx/devkit/internal';
import { CodegenModule } from '@rasm/nx/codegen-module';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { Traversal } from '@rasm/nx/traversal';
import { Array, Cause, Clock, Deferred, Effect, FileSystem, Filter, Formatter, Function, Option, Order, Record, Schema, Semaphore, Stream, Struct } from 'effect';

import { openSolution } from '#/open-solution';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPT = /\.(?:[cm]?[jt]s|[jt]sx)$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEmit = Schema.decodeUnknownOption(Schema.Struct({ outDir: Schema.String }));
const declarations = Filter.fromPredicate((file: string) => (file.endsWith('.ts') ? basename(file).includes('.d.') : /\.d\.[cm]ts$/v.test(file)));
const ask = <A>(subject: string, request: () => Promise<A>) => Effect.tryPromise({ try: request, catch: (cause) => new Cause.UnknownError(cause, `the compiler refused ${subject}`) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const buildExecutor = executor.batch(
    Schema.Struct({
        compiler: executor.withDefault(Schema.NonEmptyString, 'typescript', 'Package whose async API compiles'),
        solution: executor.withDefault(Schema.NonEmptyString, 'tsconfig.json', 'Workspace-relative config whose references name one program per runtime'),
        outDir: Schema.NonEmptyString.annotate({ description: 'Workspace-relative folder the output of the project replaces once no diagnostic is left' }),
        emitDeclarationOnly: executor.withDefault(Schema.Boolean, false, 'Writes the declarations dependents are hashed by, and no JavaScript'),
    }).annotate({ description: 'Checks the files of each batched project under every runtime whose config lists them, sharing a compiler process per solution and compiler and reading dependencies through their declarations' }),
    (batch, { root, projectGraph, taskGraph, parallel }) => {
        const optionsByProject = new Map(batch.map((task) => [task.project.name, task.options]));
        const dependenciesOf = (name: string) => (projectGraph.dependencies[name] ?? []).map(Struct.get('target'));
        const running = batch.map((task) => ({ ...task, succeeded: Deferred.makeUnsafe<boolean>() }));
        const pending = new Map(running.map(({ id, succeeded }) => [id, succeeded]));
        const slots = Semaphore.makeUnsafe(parallel);
        const groups = Map.groupBy(running, ({ options }) => Formatter.formatJson(Struct.pick(options, ['compiler', 'solution'])));
        return Stream.fromIterable(groups.values()).pipe(
            Stream.flatMap(
                (tasks) =>
                    Effect.gen(function* () {
                        const fs = yield* FileSystem.FileSystem;
                        const first = yield* Effect.fromOption(Array.head(tasks));
                        const { compiler, solution } = first.options;
                        const executorName = first.project.data.targets?.[first.target]?.executor;
                        const { api, library, loadFileSystem, parsedConfigs } = yield* openSolution(root, compiler, solution);
                        const fileSystem = yield* loadFileSystem;
                        const programAt = Record.fromIterableBy(parsedConfigs, Struct.get('path'));
                        const reachablePaths = Record.map(programAt, (_, path) => new Set(Traversal.from([path], (from) => programAt[from]?.references ?? [])));
                        const typescriptProjects = Record.filter(projectGraph.nodes, ({ data }) => data.metadata?.technologies?.includes('typescript') === true);
                        const roots = createProjectRootMappings(typescriptProjects);
                        const requiredProjects = new Set(
                            Traversal.from(
                                tasks.map(({ project }) => project.name),
                                dependenciesOf,
                            ),
                        );
                        const runtimes = parsedConfigs.map(({ path, files, options, references }) => ({
                            path,
                            depth: reachablePaths[path]?.size ?? 0,
                            references: new Set<string>(references),
                            byOwner: Map.groupBy(
                                files.values().filter((file) => SCRIPT.test(file)),
                                (file) => findProjectForPath(normalizePath(relative(root, file)), roots) ?? '',
                            ),
                            compilerOptions: { ...Struct.omit(options, ['declarationDir', 'outDir', 'plugins']), Effect: undefined, checkers: 1, disableSourceOfProjectReferenceRedirect: true, rootDir: root },
                        }));
                        const packages = Record.map(
                            Record.filter(typescriptProjects, (_, name) => requiredProjects.has(name)),
                            ({ data }, name) => ({
                                home: resolve(root, data.root),
                                outDir: optionsByProject.get(name)?.outDir ?? Option.getOrUndefined(Array.findFirst(Record.values(data.targets ?? {}), (target) => (target.executor === executorName ? decodeEmit(target.options) : Option.none())))?.outDir,
                                programs: runtimes.flatMap(({ byOwner, ...runtime }) =>
                                    Array.fromNullishOr(byOwner.get(name)).map((files) => {
                                        const [ambient, sources] = Array.partition(files, declarations);
                                        return { ...runtime, files, sources, sourceSet: new Set(sources), ambient, config: join(root, '.nx', data.root, relative(root, runtime.path)) };
                                    }),
                                ),
                            }),
                        );
                        const configs = Record.values(packages).flatMap(({ home, outDir, programs }) =>
                            programs.flatMap(({ config, sources }) => (outDir === undefined || sources.length === 0 ? [] : [[config, Formatter.formatJson({ compilerOptions: { composite: true, rootDir: home, outDir: resolve(root, outDir) }, files: sources })] as const])),
                        );
                        const declaredConfigs = new Set(configs.map(([path]) => path));
                        const activeRuntimes = new Set(tasks.flatMap(({ project }) => (packages[project.name]?.programs ?? []).map(Struct.get('path'))));
                        const base = yield* Effect.acquireDisposable(
                            ask('the packages of the workspace', () => api.createSnapshot({ fileSystem: fileSystem.createFileSystemLayer(configs), createPrograms: runtimes.flatMap(({ path, compilerOptions }) => (activeRuntimes.has(path) ? [{ rootFiles: [], compilerOptions }] : [])) })),
                        );

                        const plans = tasks.map((task) => {
                            const { project } = task;
                            const codegen = resolve(root, project.data.root, CodegenModule.file);
                            const own = Array.sortWith(packages[project.name]?.programs ?? [], Struct.get('depth'), Order.Number);
                            const dependencies = Traversal.from([project.name], dependenciesOf, true).flatMap((name) => packages[name]?.programs ?? []);
                            const [, compiled] = Array.mapAccum(own, new Set<string>(), (earlier, { path, files, sources, sourceSet, references, compilerOptions }) => {
                                const ambient = dependencies.flatMap((other) => (other.path === path ? other.ambient : []));
                                const referencedRuntimes = own.filter((other) => references.has(other.path) && sourceSet.isDisjointFrom(other.sourceSet));
                                return [
                                    earlier.union(sourceSet),
                                    {
                                        path,
                                        files,
                                        emitted: sources.filter((file) => file !== codegen && !earlier.has(file)),
                                        programOptions: {
                                            rootFiles: files.concat(ambient),
                                            compilerOptions,
                                            options: { projectReferences: [...referencedRuntimes, ...dependencies.filter((other) => reachablePaths[path]?.has(other.path) === true)].flatMap(({ config }) => (declaredConfigs.has(config) ? [{ path: config }] : [])) },
                                        },
                                    },
                                ];
                            });
                            return { ...task, compiled };
                        });

                        const compile = Effect.fnUntraced(function* ({ files, emitted, programOptions }: (typeof plans)[number]['compiled'][number], folder: string, emittedFiles: ReadonlyMap<string, string>, emitDeclarationOnly: boolean) {
                            const snapshot = yield* Effect.acquireDisposable(ask(files[0] ?? '', () => api.createSnapshot({ fileSystem: fileSystem.createFileSystemFromSnapshot(base, fileSystem.createFileSystemLayer([...emittedFiles], { removedPaths: [folder] })), createPrograms: [programOptions] })));
                            const [program] = snapshot.operation.createdPrograms;
                            const request = <A>(requests: readonly (() => Promise<A>)[]) => Effect.forEach(requests, (send) => ask(files[0] ?? '', send), { concurrency: 'unbounded' });
                            const [diagnostics, emits] = yield* Effect.all(
                                [
                                    request([() => program.getProgramDiagnostics(), () => program.getGlobalDiagnostics(), () => program.getSyntacticDiagnostics(files), () => program.getSemanticDiagnostics(files)]),
                                    request(emitted.length === 0 ? [] : [() => program.getDeclarationEmit(emitted), ...(emitDeclarationOnly ? [] : [() => program.getJavaScriptEmit(emitted)])]),
                                ],
                                { concurrency: 'unbounded' },
                            );
                            return { diagnostics: [...diagnostics.flat(), ...emits.flatMap(Struct.get('diagnostics'))], outputs: emits.flatMap(({ outputFiles }) => [...outputFiles]) };
                        }, Effect.scoped);
                        const compileProject = Effect.fnUntraced(function* ({ project, compiled, options: { outDir, emitDeclarationOnly } }: (typeof plans)[number]) {
                            const folder = resolve(root, outDir);
                            const results = yield* Effect.reduce(
                                compiled,
                                () => ({ diagnostics: [...new Set([resolve(root, solution), ...compiled.map(Struct.get('path'))])].flatMap((path) => programAt[path]?.errors ?? []), emittedFiles: new Map<string, string>() }),
                                Effect.fnUntraced(function* ({ diagnostics, emittedFiles }, program) {
                                    const next = yield* compile(program, folder, emittedFiles, emitDeclarationOnly);
                                    return { diagnostics: [...diagnostics, ...next.diagnostics], emittedFiles: new Map([...emittedFiles, ...next.outputs.map(([file, { text }]) => [join(folder, relative(resolve(root, project.data.root), file)), text] as const)]) };
                                }),
                            );
                            const terminalOutput = library.formatDiagnostics(library.sortAndDeduplicateDiagnostics(results.diagnostics), api);
                            yield* terminalOutput === ''
                                ? Effect.gen(function* () {
                                      const stagingFolder = yield* fs.makeTempDirectoryScoped();
                                      const outputs = [...results.emittedFiles].map(([file, text]) => [join(stagingFolder, relative(folder, file)), text] as const);
                                      yield* Effect.forEach(Array.dedupe(outputs.map(([outputPath]) => dirname(outputPath))), (dir) => fs.makeDirectory(dir, { recursive: true }), { concurrency: 'unbounded', discard: true });
                                      yield* Effect.forEach(outputs, ([outputPath, text]) => fs.writeFileString(outputPath, text), { concurrency: 'unbounded', discard: true });
                                      yield* install([[stagingFolder, folder]]);
                                  })
                                : Effect.void;
                            return { success: terminalOutput === '', terminalOutput };
                        }, Effect.scoped);

                        return Stream.fromIterable(plans).pipe(
                            Stream.mapEffect(
                                Effect.fnUntraced(function* (plan) {
                                    const { id, succeeded } = plan;
                                    const outcomes = yield* Effect.forEach(
                                        (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(pending.get(dependency.id))),
                                        (deferred) => Deferred.await(deferred),
                                        { concurrency: 'unbounded' },
                                    );
                                    const run = Effect.gen(function* () {
                                        const startTime = yield* Clock.currentTimeMillis;
                                        const outcome = yield* compileProject(plan);
                                        const endTime = yield* Clock.currentTimeMillis;
                                        return [{ task: id, result: { ...outcome, startTime, endTime } } satisfies BatchExecutorTaskResult];
                                    });
                                    const results = outcomes.every(Function.identity) ? yield* slots.withPermit(run) : [];
                                    yield* Deferred.succeed(
                                        succeeded,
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

export { buildExecutor };
