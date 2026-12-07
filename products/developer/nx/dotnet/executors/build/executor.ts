import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Effect, Equal, FileSystem, Function, Graph, Option, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

const Outcomes = Schema.fromJsonString(
    Schema.Struct({
        projects: Schema.Record(Schema.String, Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite })),
        batchErrors: Schema.String,
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const buildDotnet = executor.batch(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet, its verb first' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths the target outputs name as {options.outputs.<n>}' }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({
            description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents',
        }),
    }).annotate({
        description: 'Runs a dotnet verb, or the MSBuild target -t names, over batched projects of one command in one MSBuild run, each decided by the binary log',
    }),
    (tasks, { root, taskGraph }) => {
        const positions = new Map(tasks.map(({ id }, index) => [id, index] as const));
        const ordered = Graph.fromSnapshot({
            type: 'directed',
            nodes: tasks.map((data, index) => ({ index, data })),
            edges: tasks.flatMap(({ id }, target) => (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(positions.get(dependency.id))).map((source) => ({ source, target, data: undefined }))).map((edge, index) => ({ ...edge, index })),
        }).pipe(Graph.topo(), Graph.values);
        const batches = Array.matchLeft(Array.fromIterable(ordered), {
            onEmpty: () => [],
            onNonEmpty: (head, tail) =>
                Array.reduce(tail, [Array.of(head)], (grouped, task) => {
                    const required = Array.map(taskGraph?.dependencies[task.id] ?? [], Struct.get('id'));
                    const after = grouped.findLastIndex((group) => Array.intersection(required, Array.map(group, Struct.get('id'))).length > 0);
                    const at = grouped.findIndex(([{ options }], index) => index >= after && Equal.equals(Struct.omit(options, ['project', 'outputs']), Struct.omit(task.options, ['project', 'outputs'])));
                    return Option.getOrElse(Array.modify(grouped, at, Array.append(task)), () => [...grouped, Array.of(task)]);
                }),
        });
        return Stream.fromIterable(batches).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const fs = yield* FileSystem.FileSystem;
                    const folder = yield* fs.makeTempDirectoryScoped();
                    const log = join(folder, 'batch.binlog');
                    const projects = Array.map(group, ({ options }) => resolve(root, options.project));
                    const {
                        command: [verb, ...switches],
                        solution = {},
                        __unparsed__,
                    } = Array.headNonEmpty(group).options;
                    yield* fs.writeFileString(join(folder, 'projects'), projects.join('\n'));
                    const properties = yield* Array.match(
                        Record.collect(solution, (project, configuration) => ({ name: 'ProjectConfiguration', attributes: { Project: project, AbsolutePath: resolve(root, project) }, children: [configuration] })),
                        {
                            onEmpty: () => Effect.succeed(''),
                            onNonEmpty: (children) =>
                                Stream.fromIterable(Xml.toEvents({ name: 'SolutionConfiguration', attributes: {}, children })).pipe(
                                    Stream.pipeThroughChannel(Xml.encode()),
                                    Stream.run(fs.sink(join(folder, 'solution'))),
                                    Effect.as(`CurrentSolutionConfigurationContents=$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)solution'))`),
                                ),
                        },
                    );
                    yield* fs.writeFileString(
                        join(folder, 'batch.proj'),
                        `<Project>
                            <ItemGroup>
                                <ProjectReference Include="$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)projects').Split('%0A'))" />
                                <RestoreGraphProjectInputItems Include="@(ProjectReference)" />
                            </ItemGroup>
                            ${['Build', 'Rebuild', 'Clean', 'Publish', 'Pack'].map((target) => `<Target Name="${target}"><MSBuild Projects="@(ProjectReference)" Targets="${target}" Properties="${properties}" BuildInParallel="true" /></Target>`).join('')}
                            <Import Project="$(MSBuildToolsPath)/NuGet.targets" />
                        </Project>`,
                    );
                    const built = yield* run(['dotnet', verb, join(folder, 'batch.proj'), ...switches, '-warnAsError', `-bl:${log}`, ...__unparsed__], { cwd: root }).pipe(
                        Effect.map(({ stdout, stderr }) => Result.succeed([stdout, stderr].filter(String.isNonEmpty).join('\n'))),
                        Effect.catchTag('ExitError', (error) => fs.access(log).pipe(Effect.as(Result.fail([error.stdout, error.stderr].filter(String.isNonEmpty).join('\n') || error.message)), Effect.mapError(Function.constant(error)))),
                    );
                    const { stdout } = yield* run(['dotnet', fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll')), 'results', root, log], { cwd: root, env: { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1' } });
                    const outcomes = yield* Schema.decodeEffect(Outcomes)(stdout);
                    const output = Result.merge(built);
                    const failed = outcomes.batchErrors || (Result.isFailure(built) && projects.every((project) => outcomes.projects[project]?.success === true) ? output : '');
                    return Array.zipWith(
                        group,
                        Array.map(projects, (project) => outcomes.projects[project]),
                        ({ id }, outcome) => ({
                            task: id,
                            result: Option.match(Option.liftPredicate(failed, String.isNonEmpty), {
                                onNone: () => outcome ?? { success: false, terminalOutput: output },
                                onSome: (errors) => ({ ...outcome, success: false, terminalOutput: [outcome?.terminalOutput ?? '', errors].filter(String.isNonEmpty).join('\n') }),
                            }),
                        }),
                    );
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildDotnet };
