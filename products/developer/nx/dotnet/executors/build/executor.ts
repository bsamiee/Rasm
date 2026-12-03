import { fileURLToPath } from 'node:url';
import { batched, spawned, Words } from '@rasm/nx/runtime';
import { Array, Effect, Equal, FileSystem, Function, Option, Path, Record, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

const Outcomes = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = batched(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file to build' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'dotnet verb and its switches for the configuration, which the plugin infers' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Folders and files the configuration writes, which the target's outputs name through {options.outputs.<n>}" }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({
            description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents, which the plugin infers where a reached project lacks the configuration',
        }),
        __unparsed__: Words,
    }).annotate({
        title: 'Build',
        description: "Runs dotnet build, publish, or pack once over a generated traversal project of every batched project, as the MSBuild target named for the verb or the -t a run passes, restoring inside the run, letting MSBuild order the projects, and reporting each project's own result from the run's binary log",
    }),
    (tasks, { root, taskGraph }) => {
        const groups = tasks.reduce<readonly Array.NonEmptyReadonlyArray<(typeof tasks)[number]>[]>((held, task) => {
            const needed = Array.map(taskGraph?.dependencies[task.id] ?? [], Struct.get('id'));
            const after = held.findLastIndex((group) => Array.intersection(needed, Array.map(group, Struct.get('id'))).length > 0);
            const at = held.findIndex(([{ options }], index) => index >= after && Equal.equals(Struct.omit(options, ['project', 'outputs']), Struct.omit(task.options, ['project', 'outputs'])));
            return Option.getOrElse(Array.modify(held, at, Array.append(task)), () => [...held, [task]]);
        }, []);
        return Stream.fromIterable(groups).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
                    const folder = yield* fs.makeTempDirectoryScoped();
                    const [file, log] = [path.join(folder, 'batch.proj'), path.join(folder, 'batch.binlog')];
                    const projects = Array.map(group, ({ options }) => path.resolve(root, options.project));
                    const {
                        command: [verb, ...switches],
                        solution = {},
                        __unparsed__: words,
                    } = Array.headNonEmpty(group).options;
                    yield* fs.writeFileString(path.join(folder, 'projects'), projects.join('\n'));
                    yield* Record.isEmptyRecord(solution)
                        ? Effect.void
                        : Stream.fromIterable(
                              Xml.toEvents({
                                  name: 'SolutionConfiguration',
                                  attributes: {},
                                  children: Record.collect(solution, (project, configuration) => ({ name: 'ProjectConfiguration', attributes: { Project: project, AbsolutePath: path.resolve(root, project) }, children: [configuration] })),
                              }),
                          ).pipe(Stream.pipeThroughChannel(Xml.encode()), Stream.run(fs.sink(path.join(folder, 'solution'))));
                    yield* fs.writeFileString(
                        file,
                        `<Project>
                            <ItemGroup>
                                <ProjectReference Include="$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)projects').Split('%0A'))" />
                                <RestoreGraphProjectInputItems Include="@(ProjectReference)" />
                            </ItemGroup>
                            <PropertyGroup Condition="Exists('$(MSBuildThisFileDirectory)solution')">
                                <Solution>CurrentSolutionConfigurationContents=$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)solution'))</Solution>
                            </PropertyGroup>
                            ${['Build', 'Rebuild', 'Clean', 'Publish', 'Pack'].map((target) => `<Target Name="${target}"><MSBuild Projects="@(ProjectReference)" Targets="${target}" Properties="$(Solution)" BuildInParallel="true" /></Target>`).join('')}
                            <Import Project="$(MSBuildToolsPath)/NuGet.targets" />
                        </Project>`,
                    );
                    const run = spawned(['dotnet', verb, file, ...switches, `-bl:${log}`, ...words], { cwd: root });
                    const said = yield* Effect.catchTag(run, 'UnknownError', (error) => Effect.mapError(Effect.as(fs.access(log), error.message), Function.constant(error)));
                    const outcomes = yield* Effect.flatMap(spawned(['dotnet', fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll')), 'results', root, log], { cwd: root, env: { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1' } }), Schema.decodeEffect(Outcomes));
                    return Array.zipWith(group, projects, ({ id: task }, project) => ({ task, result: outcomes[project] ?? { success: false, terminalOutput: said } }));
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
