import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { MSBuild } from '@rasm/nx/msbuild';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Equal, FileSystem, Option, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor.batch(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet, its verb first' }),
        outputs: executor.outputs,
        buildProjectReferences: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Whether MSBuild builds referenced projects within each batch' }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents' }),
    }).annotate({ description: 'Runs a dotnet verb, or the MSBuild target -t names, over batched projects of one command in one MSBuild run ordered by their dependencies, each decided by the binary log. Projects hashing an output the run writes are left for Nx to look up' }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const needs = ({ id }: (typeof tasks)[number]) => (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id)));
        const shared = ({ options }: (typeof tasks)[number]) => Struct.omit(options, ['project', 'outputs']);
        const group = Array.reduce(
            Reach(
                tasks,
                tasks.flatMap((task) => needs(task).map((source) => [source, task] as const)),
            ).topo(),
            Array.empty<(typeof tasks)[number]>(),
            (held, task) => (Equal.equals(shared(held[0] ?? task), shared(task)) && needs(task).every((source) => held.includes(source) && !(task.project.data.targets?.[task.target]?.inputs ?? []).some((input) => Predicate.hasProperty(input, 'dependentTasksOutputFiles'))) ? [...held, task] : held),
        );
        const execute = Effect.fnUntraced(function* (lead: (typeof tasks)[number]) {
            const fs = yield* FileSystem.FileSystem;
            const maxCpuCount = yield* MSBuild.maxCpuCount;
            const projects = group.map(({ options }) => resolve(root, options.project));
            const {
                project,
                command: [verb, ...switches],
                solution = {},
                buildProjectReferences,
                __unparsed__,
            } = lead.options;
            const batched = group.length > 1;
            const directory = yield* fs.makeTempDirectoryScoped();
            const entry = join(directory, 'batch.proj');
            const log = join(directory, 'build.binlog');
            const contents = yield* Array.match(
                Record.collect(solution, (file, configuration) => ({ name: 'ProjectConfiguration', attributes: { Project: file, AbsolutePath: resolve(root, file) }, children: [configuration] })),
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
            const waves = Record.toEntries(
                Array.groupBy(
                    Array.zip(
                        Array.reduce(group, Array.empty<number>(), (held, task) => [...held, 1 + Array.reduce(needs(task), 0, (deepest, source) => Math.max(deepest, held[group.indexOf(source)] ?? 0))]),
                        projects,
                    ),
                    ([wave]) => `${wave}`,
                ),
            );
            yield* batched
                ? Effect.andThen(
                      Effect.forEach(waves, ([wave, members]) => fs.writeFileString(join(directory, `${wave}.projects`), members.map(([, file]) => file).join('\n')), { discard: true }),
                      fs.writeFileString(
                          entry,
                          `<Project>
                                <PropertyGroup>
                                    <BatchTargets Condition="'$(BatchTargets)' == ''">Build</BatchTargets>
                                </PropertyGroup>
                                <ItemGroup>
                                    ${waves.map(([wave]) => `<ProjectReference Include="$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)${wave}.projects').Split('%0A'))" Wave="${wave}" />`).join('')}
                                    <RestoreGraphProjectInputItems Include="@(ProjectReference)" />
                                </ItemGroup>
                                ${['Build', 'Rebuild', 'Clean', 'Publish', 'Pack'].map((target) => `<Target Name="${target}"><MSBuild Projects="@(ProjectReference)" Targets="${target === 'Build' ? '$(BatchTargets)' : target}" BuildInParallel="true" Condition="'%(ProjectReference.Wave)' != ''" /></Target>`).join('')}
                                <Import Project="$(MSBuildToolsPath)/NuGet.targets" />
                            </Project>`,
                      ),
                  )
                : Effect.void;
            const { success, output } = yield* run(
                [
                    'dotnet',
                    verb,
                    batched ? entry : resolve(root, project),
                    '-check',
                    '-mt:false',
                    ...Option.toArray(maxCpuCount).map((count) => `-m:${count}`),
                    ...(batched ? [`-bl:${log}`] : []),
                    ...switches,
                    ...Array.fromNullishOr(buildProjectReferences).map((enabled) => `-p:BuildProjectReferences=${enabled}`),
                    ...__unparsed__,
                ],
                { cwd: root, env: { ...MSBuild.environment, ...contents } },
            ).pipe(
                Effect.map(({ stdout, stderr }) => ({ success: true, output: `${stdout}${stderr}` })),
                Effect.catchTag('ExitError', ({ stdout, stderr, message }) => Effect.succeed({ success: false, output: String.isNonEmpty(stdout + stderr) ? `${stdout}${stderr}` : message })),
            );
            const { projects: outcomes, batchErrors } = batched && (yield* fs.exists(log)) ? yield* (yield* MSBuild.results(root))(log) : { projects: Record.fromIterableWith(projects, (file) => [file, { success, terminalOutput: output }] as const), batchErrors: '' };
            const stopped = projects.some((file) => outcomes[file]?.success === false);
            const unexplained = success || stopped ? batchErrors : output;
            return Array.zip(group, projects).flatMap(([{ id }, file]) => {
                const { success: succeeded = false, terminalOutput = '', ...times } = outcomes[file] ?? {};
                return outcomes[file] === undefined && stopped
                    ? []
                    : [
                          {
                              task: id,
                              result: {
                                  ...times,
                                  success: succeeded && String.isEmpty(unexplained),
                                  terminalOutput: Array.dedupe([succeeded || String.isNonEmpty(terminalOutput) ? terminalOutput : output, unexplained])
                                      .filter(String.isNonEmpty)
                                      .join('\n'),
                              },
                          },
                      ];
            });
        }, Effect.scoped);
        return Array.match(group, { onEmpty: () => Stream.empty, onNonEmpty: ([lead]) => Stream.fromIterableEffect(execute(lead)) });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
