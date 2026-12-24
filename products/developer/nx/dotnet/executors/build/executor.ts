import { join, resolve } from 'node:path';
import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { MsbuildAnalyzer } from '@rasm/nx/msbuild-analyzer';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { spawn } from '@rasm/process/child/spawn';
import { ExitError } from '@rasm/process/errors';
import { Array, Console, Deferred, Effect, FileSystem, Formatter, Option, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

import { restore } from '#/restore';

// --- [VALUES] --------------------------------------------------------------------------

const TARGETS = ['Build', 'Rebuild', 'Clean', 'Publish', 'Pack'];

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
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents' }),
    }).annotate({ description: 'Runs a dotnet verb, or the MSBuild target -t names, over the batched projects of one command that wait for no other task of the batch, in one MSBuild run reporting each project as it ends. Nx looks the others up again once their dependencies are built' }),
    (tasks, context) => {
        const { root, taskGraph } = context;
        const members = new Set(tasks.map(Struct.get('id')));
        const ready = tasks.filter(({ id }) => !(taskGraph?.dependencies[id] ?? []).some((dependency) => members.has(dependency.id))).map((task) => ({ ...task, file: resolve(root, task.options.project), result: Deferred.makeUnsafe<typeof Outcome.Type>() }));
        const groups = Record.values(Array.groupBy(ready, ({ options: { command, buildProjectReferences, solution = {}, __unparsed__ } }) => Formatter.formatJson({ command, buildProjectReferences, hasSolution: !Record.isEmptyRecord(solution), __unparsed__ }))).flatMap((bucket) =>
            Array.reduce(bucket, Array.empty<{ readonly tasks: Array.NonEmptyReadonlyArray<(typeof ready)[number]>; readonly solution: Record.ReadonlyRecord<string, string> }>(), (acc, task) => {
                const taskSolution = task.options.solution ?? {};
                const index = acc.findIndex(({ solution }) => Record.toEntries(taskSolution).every(([reached, mode]) => solution[reached] === undefined || solution[reached] === mode));
                return index === -1 ? [...acc, { tasks: Array.make(task), solution: taskSolution }] : acc.map((entry, at) => (at === index ? { tasks: Array.append(entry.tasks, task), solution: { ...entry.solution, ...taskSolution } } : entry));
            }),
        );
        return Stream.fromIterable(ready).pipe(
            Stream.mapEffect(
                ({ id, result }) =>
                    result.pipe(
                        Deferred.await,
                        Effect.map((outcome) => ({ task: id, result: outcome })),
                    ),
                { concurrency: 'unbounded', unordered: true },
            ),
            Stream.mergeEffect(
                Effect.gen(function* () {
                    const [maxCpuCount, loggerBinary] = yield* Effect.all([MsbuildAnalyzer.maxCpuCount, Effect.cached(MsbuildAnalyzer.locate(root).pipe(Effect.flatMap(Effect.fromResult), Effect.flatMap(Struct.get('binary'))))]);
                    const execute = Effect.fnUntraced(function* ({ tasks: group, solution }: (typeof groups)[number]) {
                        const fs = yield* FileSystem.FileSystem;
                        const {
                            file,
                            options: {
                                command: [verb, ...switches],
                                buildProjectReferences,
                                __unparsed__,
                            },
                        } = Array.headNonEmpty(group);
                        yield* restore(context, group);
                        yield* Effect.forEach(Array.dedupe(group.map(({ options }) => NxWorkspace.dataDirectory(root, 'msbuild', `${options.project}.lock`))).toSorted(), Runtime.hold, { discard: true });
                        const single = group.length === 1;
                        const subject = yield* single
                            ? Effect.succeed([file])
                            : Effect.gen(function* () {
                                  const directory = yield* fs.makeTempDirectoryScoped();
                                  const entry = join(directory, 'batch.proj');
                                  yield* fs.writeFileString(join(directory, 'projects'), group.map(Struct.get('file')).join('\n'));
                                  yield* fs.writeFileString(
                                      entry,
                                      `<Project>
                                          <ItemGroup>
                                              <ProjectReference Include="$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)projects').Split('%0A'))" />
                                              <RestoreGraphProjectInputItems Include="@(ProjectReference)" />
                                          </ItemGroup>
                                          ${TARGETS.map((target) => `<Target Name="${target}"><MSBuild Projects="@(ProjectReference)" Targets="${target}" BuildInParallel="true" /></Target>`).join('')}
                                          <Import Project="$(MSBuildToolsPath)/NuGet.targets" />
                                      </Project>`,
                                  );
                                  return [entry, `-logger:Outcomes,${yield* loggerBinary}`];
                              });
                        const contents = yield* Array.match(
                            Record.collect(solution, (reached, configuration) => ({ name: 'ProjectConfiguration', attributes: { Project: reached, AbsolutePath: resolve(root, reached) }, children: [configuration] })),
                            {
                                onEmpty: () => Effect.succeed({}),
                                onNonEmpty: (children) =>
                                    Stream.fromIterable(Xml.toEvents({ name: 'SolutionConfiguration', attributes: {}, children })).pipe(
                                        Stream.pipeThroughChannel(Xml.encodeString()),
                                        Stream.mkString,
                                        Effect.map((CurrentSolutionConfigurationContents) => ({ CurrentSolutionConfigurationContents })),
                                    ),
                            },
                        );
                        const command = ['dotnet', verb, ...subject, '-check', '-mt:false', ...Option.toArray(maxCpuCount).map((count) => `-m:${count}`), ...switches, ...Array.fromNullishOr(buildProjectReferences).map((enabled) => `-p:BuildProjectReferences=${enabled}`), ...__unparsed__] as const;
                        const handle = yield* spawn(command, { cwd: root, env: { ...MsbuildAnalyzer.environment, ...contents }, stdin: 'ignore' });
                        const [stdout, stderr, reason] = yield* Effect.all(
                            [
                                handle.stdout.pipe(Stream.decodeText, Stream.mkString),
                                handle.stderr.pipe(
                                    Stream.decodeText,
                                    Stream.splitLines,
                                    Stream.mapEffect((line) =>
                                        Option.match(decodeOutcome(line), {
                                            onNone: () => Effect.succeed([line]),
                                            onSome: ({ project, ...outcome }) =>
                                                Effect.forEach(
                                                    group.filter((task) => (platform === 'win32' ? task.file.toLowerCase() === project.toLowerCase() : task.file === project) && (outcome.success || String.isNonEmpty(outcome.terminalOutput))),
                                                    ({ result }) => Deferred.succeed(result, outcome),
                                                ).pipe(Effect.as(Array.empty<string>())),
                                        }),
                                    ),
                                    Stream.runCollect,
                                ),
                                handle.exitStatus,
                            ],
                            { concurrency: 'unbounded' },
                        );
                        const succeeded = reason._tag === 'Exited' && reason.code === 0;
                        const unattributedStderr = stderr.flat().filter((line) => String.isNonEmpty(line.trim()));
                        const stderrOutput = unattributedStderr.join('\n');
                        const terminalOutput = [stdout, stderrOutput].filter(String.isNonEmpty).join('\n');
                        yield* Effect.forEach(group, ({ result }) => Deferred.succeed(result, { success: succeeded && single, terminalOutput }), { discard: true });
                        const outcomes = yield* Effect.forEach(group, ({ result }) => Deferred.await(result));
                        const droppedStderr = !single && unattributedStderr.length > 0 && outcomes.every((outcome) => outcome.terminalOutput !== terminalOutput);
                        yield* succeeded && droppedStderr ? Console.error(stderrOutput) : Effect.void;
                        yield* succeeded || (reason._tag === 'Exited' && outcomes.some(({ success }) => !success) && !droppedStderr) ? Effect.void : ExitError.of({ subject: command.join(' '), reason, stdout, stderr: stderrOutput, cwd: root });
                    }, Effect.scoped);
                    yield* Effect.forEach(groups, execute, { discard: true });
                }),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
