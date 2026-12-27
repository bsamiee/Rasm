import { relative, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Chunk, Console, Deferred, Effect, FileSystem, Formatter, Function, Option, Order, Record, Ref, Schema, Stream, String, Struct } from 'effect';
import { restoreExecutor } from '#/executors/restore/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

const Outcome = Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, ...Struct.Record(['startTime', 'endTime'], Schema.optionalKey(Schema.Finite)) });
const decodeOutcome = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ project: Schema.String, ...Outcome.fields })));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const buildExecutor = executor.batch(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet, its verb first' }),
        outputs: executor.outputs,
        buildProjectReferences: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Whether MSBuild builds referenced projects within each batch' }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct(Struct.Record(['configuration', 'platform'], Schema.String)))).annotate({ description: 'Configuration and platform of each project file the build reaches, its own included, which the solution of a shared run states' }),
    }).annotate({ description: 'Runs a dotnet verb, or the MSBuild target -t names, over the batched projects of one command as one solution in one MSBuild run, each after the projects it depends on, reporting each as it ends' }),
    (tasks, context) => {
        const { root, taskGraph } = context;
        const members = tasks.map((task) => ({ ...task, file: resolve(root, task.options.project), run: Formatter.formatJson(Struct.pick(task.options, ['command', 'buildProjectReferences', '__unparsed__'])), result: Deferred.makeUnsafe<Option.Option<typeof Outcome.Type>>() }));
        type Member = (typeof members)[number];
        const byId = new Map(members.map((member) => [member.id, member] as const));
        const required = new Map(members.map((subject) => [subject, Traversal.from([subject], ({ id }) => (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id))), true)] as const));
        const requires = (subject: Member, test: (dependency: Member) => boolean) => required.get(subject)?.some(test) === true;
        return Stream.fromIterable(members).pipe(
            Stream.mapEffect(({ id, result }) => result.pipe(Deferred.await, Effect.map(Option.map((outcome) => ({ task: id, result: outcome }))), Effect.map(Option.toArray)), { concurrency: 'unbounded', unordered: true }),
            Stream.flattenIterable,
            Stream.mergeEffect(
                Effect.gen(function* () {
                    const [maxCpuCount, analyzer, compilerPipe] = yield* Effect.all([MsbuildAnalyzer.maxCpuCount, Effect.cached(MsbuildAnalyzer.locateEvaluator(root)), MsbuildAnalyzer.startCompilerServer(root), restoreExecutor.prepare(context)]);
                    const execute = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<Member>) {
                        const fs = yield* FileSystem.FileSystem;
                        const {
                            file,
                            options: {
                                command: [verb, ...switches],
                                buildProjectReferences,
                                __unparsed__,
                            },
                        } = Array.headNonEmpty(group);
                        yield* Effect.forEach(Array.dedupe(group.map(({ options }) => NxWorkspace.dataDirectory(root, 'msbuild', `${options.project}.lock`))).toSorted(), NxRuntime.lock, { discard: true });
                        yield* Effect.forEach(
                            group.flatMap(({ options }) => options.outputs ?? []).map((output) => resolve(root, output.replaceAll('\\', ''))),
                            (output) =>
                                fs.stat(output).pipe(
                                    Effect.map(({ type }) => type === 'Directory'),
                                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                                    (folder) => Effect.when(fs.remove(output, { recursive: true }), folder),
                                ),
                            { discard: true },
                        );
                        const single = group.length === 1;
                        const configurations = Record.fromEntries(group.flatMap(({ options }) => Record.toEntries(options.solution ?? {})));
                        const subject = yield* single && Array.dedupe(Record.values(configurations).map(Struct.get('configuration'))).length < 2
                            ? Effect.succeed([file])
                            : Effect.gen(function* () {
                                  const builtProjects = new Set(group.map(({ options }) => options.project));
                                  const solution = yield* restoreExecutor.writeSolution(yield* fs.makeTempDirectoryScoped(), [
                                      ...group.map((each) => ({
                                          path: each.file,
                                          requires: Array.dedupe((required.get(each) ?? []).filter((dependency) => dependency.file !== each.file && builtProjects.has(dependency.options.project)).map(Struct.get('file'))),
                                          buildConfiguration: configurations[each.options.project],
                                      })),
                                      ...Record.collect(
                                          Record.filter(configurations, (_, reached) => !builtProjects.has(reached)),
                                          (reached, buildConfiguration) => ({ path: resolve(root, reached), buildConfiguration, isBuilt: false }),
                                      ),
                                  ]);
                                  return [solution, `-logger:Outcomes,${(yield* analyzer).binary}`, '-p:OnlyReferenceAndBuildProjectsEnabledInSolutionConfiguration=false'];
                              });
                        const command = [
                            'dotnet',
                            verb,
                            ...subject,
                            '-check',
                            '-mt:false',
                            ...Option.toArray(maxCpuCount).map((count) => `-m:${count}`),
                            ...Option.toArray(compilerPipe).map((pipe) => `-p:SharedCompilationId=${pipe}`),
                            ...switches,
                            ...Array.fromNullishOr(buildProjectReferences).map((enabled) => `-p:BuildProjectReferences=${enabled}`),
                            ...__unparsed__,
                        ] as const;
                        const rows = yield* Ref.make(Chunk.empty<{ readonly line: string; readonly ended: readonly Member[]; readonly success: boolean }>());
                        const attribute = (line: string) =>
                            Option.match(decodeOutcome(line), {
                                onNone: () => Ref.update(rows, Chunk.append({ line, ended: [], success: false })),
                                onSome: ({ project, ...outcome }) => {
                                    const ended = group.filter((member) => relative(member.file, project) === '' && (outcome.success || String.isNonEmpty(outcome.terminalOutput)));
                                    return Effect.andThen(
                                        Ref.update(rows, Chunk.append({ line: '', ended, success: outcome.success })),
                                        Effect.forEach(ended, ({ result }) => Deferred.succeed(result, Option.some(outcome)), { discard: true }),
                                    );
                                },
                            });
                        const execution = yield* runProcess(command, { cwd: root, env: { ...MsbuildAnalyzer.environment, TMPDIR: yield* fs.makeTempDirectoryScoped() }, accepts: Function.constTrue, onLine: (line, from) => (from === 'stderr' ? attribute(line) : Effect.void) });
                        const { stdout } = execution;
                        const read = Chunk.toReadonlyArray(yield* Ref.get(rows));
                        const succeeded = execution.hasExitCode(0);
                        const unattributed = read.map(Struct.get('line')).join('\n').trim();
                        const reported = new Map(read.flatMap(({ ended, success }) => ended.map((each) => [each, success] as const)));
                        const passed = new Set(group.filter((each) => reported.get(each) ?? (succeeded && single)));
                        const groupMembers = new Set(group);
                        const left = group.filter((each) => !reported.has(each) && !requires(each, (dependency) => groupMembers.has(dependency) && !passed.has(dependency)));
                        yield* Effect.forEach(left, (each) => Deferred.succeed(each.result, Option.some({ success: passed.has(each), terminalOutput: single ? [stdout, unattributed].filter(String.isNonEmpty).join('\n') : '' })), { discard: true });
                        const shared = single ? [] : Array.take([unattributed, left.length > 0 ? stdout : ''].filter(String.isNonEmpty), 1);
                        return yield* succeeded || (execution.status._tag === 'Exited' && passed.size < group.length)
                            ? Effect.as(
                                  Effect.forEach(shared, (text) => Console.error(text)),
                                  passed,
                              )
                            : execution.toError().withOutput({ stderr: unattributed });
                    }, Effect.scoped);
                    yield* Stream.unfold(members, (left) => {
                        const waiting = new Set(left);
                        const ready = left.filter((each) => !requires(each, (dependency) => waiting.has(dependency) && dependency.run !== each.run));
                        return Array.match(Record.values(Array.groupBy(ready, Struct.get('run'))), {
                            onEmpty: () => Effect.undefined,
                            onNonEmpty: (runs) => {
                                const group = Array.max(runs, Order.mapInput(Order.Number, Array.length));
                                const groupMembers = new Set<Member>(group);
                                return Effect.map(execute(group), (passed) => [passed, left.filter((each) => !groupMembers.has(each) && !requires(each, (dependency) => groupMembers.has(dependency) && !passed.has(dependency)))] as const);
                            },
                        });
                    }).pipe(Stream.runDrain);
                    yield* Effect.forEach(members, ({ result }) => Deferred.succeed(result, Option.none()), { discard: true });
                }),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildExecutor };
