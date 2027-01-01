import { relative, resolve } from 'node:path';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Chunk, Console, Effect, FileSystem, Formatter, Function, HashMap, Option, Order, Queue, Record, Ref, Schema, Stream, String, Struct } from 'effect';
import { restoreExecutor } from '#/executors/restore/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOutcome = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ project: Schema.String, success: Schema.Boolean, terminalOutput: Schema.String, ...Struct.Record(['startTime', 'endTime'], Schema.optionalKey(Schema.Finite)) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        const members = tasks.map((task) => ({ ...task, file: resolve(root, task.options.project), run: Formatter.formatJson(Struct.pick(task.options, ['command', 'buildProjectReferences', '__unparsed__'])) }));
        type Member = (typeof members)[number];
        const byId = new Map(members.map((member) => [member.id, member] as const));
        const required = new Map(members.map((subject) => [subject, Traversal.from([subject], ({ id }) => (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id))), true)] as const));
        const requires = (subject: Member, test: (dependency: Member) => boolean) => required.get(subject)?.some(test) === true;
        return Stream.callback<BatchExecutorTaskResult, Error, NxRuntime['Services']>(
            Effect.fnUntraced(function* (queue) {
                const [maxCpuCount, analyzer, compilerPipe, cli] = yield* Effect.all([MsbuildAnalyzer.maxCpuCount, Effect.cached(MsbuildAnalyzer.locateEvaluator(root)), MsbuildAnalyzer.startCompilerServer(root), restoreExecutor.prepare(context, undefined, tasks)]);
                const execute = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<Member>) {
                    const fs = yield* FileSystem.FileSystem;
                    const [
                        {
                            file,
                            options: {
                                command: [verb, ...switches],
                                buildProjectReferences,
                                __unparsed__,
                            },
                        },
                    ] = group;
                    const projects = Array.groupBy(group, Struct.get('file'));
                    yield* Effect.forEach(
                        Record.values(projects)
                            .map(([{ options }]) => NxWorkspace.dataDirectory(root, 'msbuild', `${options.project}.lock`))
                            .toSorted(),
                        NxRuntime.lock,
                        { discard: true },
                    );
                    yield* Effect.forEach(
                        Array.dedupe(group.flatMap(({ options }) => options.outputs ?? []).map((output) => resolve(root, output.replaceAll('\\', '')))),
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
                              const solution = yield* restoreExecutor.writeSolution(yield* fs.makeTempDirectoryScoped(), [
                                  ...Record.collect(projects, (path, owners) => ({
                                      path,
                                      requires: Array.dedupe(
                                          owners
                                              .flatMap((each) => required.get(each) ?? [])
                                              .map(Struct.get('file'))
                                              .filter((dependency) => dependency !== path && Record.has(projects, dependency)),
                                      ),
                                      buildConfiguration: configurations[owners[0].options.project],
                                  })),
                                  ...Record.collect(
                                      Record.filter(configurations, (_, reached) => !Record.has(projects, resolve(root, reached))),
                                      (reached, buildConfiguration) => ({ path: resolve(root, reached), buildConfiguration, isBuilt: false }),
                                  ),
                              ]);
                              return [solution, `-logger:Outcomes,${(yield* analyzer).binary}`, '-p:OnlyReferenceAndBuildProjectsEnabledInSolutionConfiguration=false'];
                          });
                    const command = [
                        ...cli,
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
                    const lines = yield* Ref.make(Chunk.empty<string>());
                    const results = yield* Ref.make(HashMap.empty<string, boolean>());
                    const attribute = (line: string) =>
                        Option.match(decodeOutcome(line), {
                            onNone: () => Ref.update(lines, Chunk.append(line)),
                            onSome: Effect.fnUntraced(function* ({ project, ...result }) {
                                yield* Ref.update(lines, Chunk.append(''));
                                const ended = result.success || String.isNonEmpty(result.terminalOutput) ? (projects[project] ?? group.filter((member) => relative(member.file, project) === '')) : [];
                                const earlier = yield* Ref.getAndUpdate(results, HashMap.setMany(ended.map(({ id }) => [id, result.success] as const)));
                                yield* Queue.offerAll(
                                    queue,
                                    ended.filter(({ id }) => !HashMap.has(earlier, id)).map(({ id }) => ({ task: id, result })),
                                );
                            }),
                        });
                    const execution = yield* runProcess(command, { cwd: root, env: { ...MsbuildAnalyzer.environment, TMPDIR: yield* fs.makeTempDirectoryScoped() }, accepts: Function.constTrue, capture: ['stdout'], onLine: (line, from) => (from === 'stderr' ? attribute(line) : Effect.void) });
                    const succeeded = execution.hasExitCode(0);
                    const unattributed = Chunk.join(yield* Ref.get(lines), '\n').trim();
                    const reported = yield* Ref.get(results);
                    const failed = new Set(group.filter(({ id }) => !Option.getOrElse(HashMap.get(reported, id), () => succeeded && single)));
                    const blocked = (each: Member) => requires(each, (dependency) => failed.has(dependency));
                    const left = group.filter((each) => !HashMap.has(reported, each.id) && !blocked(each));
                    yield* Queue.offerAll(
                        queue,
                        left.map((each) => ({ task: each.id, result: { success: !failed.has(each), terminalOutput: single ? [execution.stdout, unattributed].filter(String.isNonEmpty).join('\n') : '' } })),
                    );
                    const shared = !single && left.length > 0 && String.isEmpty(unattributed) ? execution.stdout : unattributed;
                    return yield* succeeded || (execution.status._tag === 'Exited' && failed.size > 0) ? Effect.as((!single || left.length === 0) && String.isNonEmpty(shared) ? Console.error(shared) : Effect.void, blocked) : execution.toError().withOutput({ stderr: unattributed });
                }, Effect.scoped);
                yield* Stream.unfold(members, (left) => {
                    const waiting = new Set(left);
                    const ready = left.filter((each) => !requires(each, (dependency) => waiting.has(dependency) && dependency.run !== each.run));
                    return Array.match(Record.values(Array.groupBy(ready, Struct.get('run'))), {
                        onEmpty: () => Effect.undefined,
                        onNonEmpty: (runs) => {
                            const group = Array.max(runs, Order.mapInput(Order.Number, Array.length));
                            const groupMembers = new Set<Member>(group);
                            return Effect.map(execute(group), (blocked) => [group, left.filter((each) => !groupMembers.has(each) && !blocked(each))] as const);
                        },
                    });
                }).pipe(Stream.runDrain);
                yield* Queue.end(queue);
            }),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildExecutor };
