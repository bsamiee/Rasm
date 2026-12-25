import { relative, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { spawn } from '@rasm/process/child/spawn';
import { ExitError } from '@rasm/process/errors';
import { Array, Console, Deferred, Effect, FileSystem, Formatter, Option, Order, Record, Schema, Stream, String, Struct } from 'effect';
import { restore } from '#/executors/restore/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

const Outcome = Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, ...Struct.Record(['startTime', 'endTime'], Schema.optionalKey(Schema.Finite)) });
const decodeOutcome = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ project: Schema.String, ...Outcome.fields })));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor.batch(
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
        const required = new Map(members.map((subject) => [subject, Reach.from([subject], ({ id }) => (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id))), true)] as const));
        const requires = (subject: Member, test: (dependency: Member) => boolean) => required.get(subject)?.some(test) === true;
        return Stream.fromIterable(members).pipe(
            Stream.mapEffect(({ id, result }) => result.pipe(Deferred.await, Effect.map(Option.map((outcome) => ({ task: id, result: outcome }))), Effect.map(Option.toArray)), { concurrency: 'unbounded', unordered: true }),
            Stream.flattenIterable,
            Stream.mergeEffect(
                Effect.gen(function* () {
                    const [maxCpuCount, analyzer, compilerPipe] = yield* Effect.all([MsbuildAnalyzer.maxCpuCount, Effect.cached(MsbuildAnalyzer.locate(root)), MsbuildAnalyzer.startCompilerServer(root), restore.prepare(context)]);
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
                        yield* Effect.forEach(Array.dedupe(group.map(({ options }) => NxWorkspace.dataDirectory(root, 'msbuild', `${options.project}.lock`))).toSorted(), Runtime.hold, { discard: true });
                        yield* Effect.forEach(
                            group.flatMap(({ options }) => options.outputs ?? []).map((at) => resolve(root, at.replaceAll('\\', ''))),
                            (at) =>
                                fs.stat(at).pipe(
                                    Effect.map(({ type }) => type === 'Directory'),
                                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                                    (folder) => Effect.when(fs.remove(at, { recursive: true }), folder),
                                ),
                            { discard: true },
                        );
                        const single = group.length === 1;
                        const modes = Record.fromEntries(group.flatMap(({ options }) => Record.toEntries(options.solution ?? {})));
                        const subject = yield* single && Array.dedupe(Record.values(modes).map(Struct.get('configuration'))).length < 2
                            ? Effect.succeed([file])
                            : Effect.gen(function* () {
                                  const built = new Set(group.map(({ options }) => options.project));
                                  const solution = yield* restore.writeSolution(yield* fs.makeTempDirectoryScoped(), [
                                      ...group.map((each) => ({ path: each.file, requires: Array.dedupe((required.get(each) ?? []).filter((dependency) => dependency.file !== each.file && built.has(dependency.options.project)).map(Struct.get('file'))), mode: modes[each.options.project] })),
                                      ...Record.collect(
                                          Record.filter(modes, (_, reached) => !built.has(reached)),
                                          (reached, mode) => ({ path: resolve(root, reached), mode, built: false }),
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
                        const handle = yield* spawn(command, { cwd: root, env: MsbuildAnalyzer.environment, stdin: 'ignore' });
                        const [stdout, rows, reason] = yield* Effect.all(
                            [
                                handle.stdout.pipe(Stream.decodeText, Stream.mkString),
                                handle.stderr.pipe(
                                    Stream.decodeText,
                                    Stream.splitLines,
                                    Stream.map((line) =>
                                        Option.match(decodeOutcome(line), {
                                            onNone: () => ({ line, ended: Array.empty<Member>(), outcome: undefined }),
                                            onSome: ({ project, ...outcome }) => ({ line: '', ended: group.filter(({ file: at }) => relative(at, project) === '' && (outcome.success || String.isNonEmpty(outcome.terminalOutput))), outcome }),
                                        }),
                                    ),
                                    Stream.tap(({ ended, outcome }) => Effect.forEach(ended, ({ result }) => Deferred.succeed(result, Option.fromUndefinedOr(outcome)), { discard: true })),
                                    Stream.runCollect,
                                ),
                                handle.exitStatus,
                            ],
                            { concurrency: 'unbounded' },
                        );
                        const succeeded = reason._tag === 'Exited' && reason.code === 0;
                        const unattributed = rows.map(Struct.get('line')).join('\n').trim();
                        const reported = new Map(rows.flatMap(({ ended, outcome }) => ended.map((each) => [each, outcome?.success === true] as const)));
                        const passed = new Set(group.filter((each) => reported.get(each) ?? (succeeded && single)));
                        const ran = new Set(group);
                        const left = group.filter((each) => !reported.has(each) && !requires(each, (dependency) => ran.has(dependency) && !passed.has(dependency)));
                        yield* Effect.forEach(left, (each) => Deferred.succeed(each.result, Option.some({ success: passed.has(each), terminalOutput: single ? [stdout, unattributed].filter(String.isNonEmpty).join('\n') : '' })), { discard: true });
                        const shared = single ? [] : Array.take([unattributed, left.length > 0 ? stdout : ''].filter(String.isNonEmpty), 1);
                        return yield* succeeded || (reason._tag === 'Exited' && passed.size < group.length)
                            ? Effect.as(
                                  Effect.forEach(shared, (text) => Console.error(text)),
                                  passed,
                              )
                            : ExitError.of({ subject: command.join(' '), reason, stdout, stderr: unattributed, cwd: root });
                    }, Effect.scoped);
                    yield* Stream.unfold(members, (left) => {
                        const waiting = new Set(left);
                        const ready = left.filter((each) => !requires(each, (dependency) => waiting.has(dependency) && dependency.run !== each.run));
                        return Array.match(Record.values(Array.groupBy(ready, Struct.get('run'))), {
                            onEmpty: () => Effect.undefined,
                            onNonEmpty: (runs) => {
                                const group = Array.max(runs, Order.mapInput(Order.Number, Array.length));
                                const ran = new Set<Member>(group);
                                return Effect.map(execute(group), (passed) => [passed, left.filter((each) => !ran.has(each) && !requires(each, (dependency) => ran.has(dependency) && !passed.has(dependency)))] as const);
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

export { build };
