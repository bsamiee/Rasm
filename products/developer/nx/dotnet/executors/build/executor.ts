import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { MsbuildAnalyzer } from '@rasm/nx/msbuild-analyzer';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Equal, FileSystem, Option, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor.batch(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet, its verb first' }),
        outputs: executor.outputs,
        buildProjectReferences: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Whether MSBuild builds referenced projects within each batch' }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents' }),
    }).annotate({ description: 'Runs a dotnet verb, or the MSBuild target -t names, over batched projects of one command in one MSBuild run ordered by their dependencies, each decided by the binary log.' }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const needs = ({ id }: (typeof tasks)[number]) => (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id)));
        const shared = ({ options }: (typeof tasks)[number]) => Struct.omit(options, ['project', 'outputs']);
        const execute = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof tasks)[number]>) {
            const fs = yield* FileSystem.FileSystem;
            const maxCpuCount = yield* MsbuildAnalyzer.maxCpuCount;
            const projects = Array.map(group, ({ options }) => resolve(root, options.project));
            const {
                project,
                command: [verb, ...switches],
                solution = {},
                buildProjectReferences,
                __unparsed__,
            } = Array.headNonEmpty(group).options;
            yield* Effect.forEach(Array.map(group, ({ options }) => join(workspaceDataDirectoryForWorkspace(root), 'msbuild', `${options.project}.lock`)).toSorted(), Runtime.hold, { discard: true });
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
                { cwd: root, env: { ...MsbuildAnalyzer.environment, ...contents } },
            ).pipe(
                Effect.map(({ stdout, stderr }) => ({ success: true, output: `${stdout}${stderr}` })),
                Effect.catchTag('ExitError', ({ stdout, stderr, message }) => Effect.succeed({ success: false, output: String.isNonEmpty(stdout + stderr) ? `${stdout}${stderr}` : message })),
            );
            const { projects: outcomes, batchErrors } = batched && (yield* fs.exists(log)) ? yield* (yield* MsbuildAnalyzer.results(root))(log) : { projects: Record.fromIterableWith(projects, (file) => [file, { success, terminalOutput: output }] as const), batchErrors: '' };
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
        return Stream.paginate(
            {
                remaining: Reach(
                    tasks,
                    tasks.flatMap((task) => needs(task).map((source) => [source, task] as const)),
                ).topo(),
                failed: new Set<string>(),
            },
            Effect.fnUntraced(function* ({ remaining, failed }) {
                const [ready, skipped] = Array.partition(remaining, (task) => (needs(task).some(({ id }) => failed.has(id)) ? Result.fail(task) : Result.succeed(task)));
                const group = Array.reduce(ready, Array.empty<(typeof tasks)[number]>(), (held, task) => (Equal.equals(shared(held[0] ?? task), shared(task)) && needs(task).every((source) => held.includes(source) || !remaining.includes(source)) ? [...held, task] : held));
                const results = [...(Array.isReadonlyArrayNonEmpty(group) ? yield* execute(group) : []), ...skipped.map(({ id }) => ({ task: id, result: { success: false, status: 'skipped' as const, terminalOutput: '' } }))];
                const reached = new Map(results.map(({ task, result }) => [task, result.success] as const));
                return [results, Option.liftPredicate({ remaining: remaining.filter(({ id }) => !reached.has(id)), failed: failed.union(new Set([...reached].flatMap(([id, success]) => (success ? [] : [id])))) }, (state) => state.remaining.length > 0)] as const;
            }),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
