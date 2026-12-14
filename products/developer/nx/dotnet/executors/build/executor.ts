import { availableParallelism } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, Equal, FileSystem, Function, Option, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { Analyzer } from '#/analyzer';

// --- [MODELS] --------------------------------------------------------------------------

const decodeOutcomes = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            projects: Schema.Record(Schema.String, Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite })),
            batchErrors: Schema.String,
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const build = executor.batch(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet, its verb first' }),
        outputs: executor.outputs,
        artifacts: Schema.optionalKey(Schema.String).annotate({ description: 'MSBuild ArtifactsPath of the project, relative to the workspace root, whose logs folder keeps the binary log of a failed task' }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({
            description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents',
        }),
    }).annotate({
        description: 'Runs a dotnet verb, or the MSBuild target -t names, over batched projects of one command in one MSBuild run, each decided by the binary log',
    }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const ordered = Reach(
            tasks,
            tasks.flatMap((task) => (taskGraph?.dependencies[task.id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id)).map((source) => [source, task] as const))),
        ).topo();
        const batches = Array.reduce(ordered, Array.empty<Array.NonEmptyArray<(typeof tasks)[number]>>(), (grouped, task) => {
            const required = Array.map(taskGraph?.dependencies[task.id] ?? [], Struct.get('id'));
            const after = grouped.findLastIndex((group) => Array.intersection(required, Array.map(group, Struct.get('id'))).length > 0);
            const at = grouped.findIndex((group, index) => index >= after && Equal.equals(Struct.omit(Array.headNonEmpty(group).options, ['project', 'outputs', 'artifacts']), Struct.omit(task.options, ['project', 'outputs', 'artifacts'])));
            return Option.getOrElse(Array.modify(grouped, at, Array.append(task)), () => [...grouped, Array.of(task)]);
        });
        return Effect.all({
            enableCheck: Config.withDefault(Config.Boolean('NX_DOTNET_BUILDCHECK'), true),
            enableBinlog: Config.option(Config.Boolean('NX_DOTNET_BINLOG')),
            maxCpuCount: Config.option(Config.schema(Schema.Int.check(Schema.isGreaterThan(0)), 'NX_DOTNET_MAX_CPU_COUNT')),
        }).pipe(
            Effect.flatMap(({ enableCheck, enableBinlog, maxCpuCount }) => {
                const wantsBinlog = (group: (typeof batches)[number]) => Option.getOrElse(enableBinlog, () => group.length > 1 || Array.headNonEmpty(group).options.__unparsed__.length > 0);
                const cpuLimit = Option.getOrElse(maxCpuCount, () => Math.max(1, Math.ceil(availableParallelism() / 2)));
                return (batches.some(wantsBinlog) ? Effect.asSome(Analyzer(root)) : Effect.succeed(Option.none<string>())).pipe(
                    Effect.map((analyzer) =>
                        Stream.fromIterable(batches).pipe(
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
                                    const withCheck = enableCheck && !__unparsed__.some((arg) => arg === '-check' || arg === '/check');
                                    const withBinlog = wantsBinlog(group) && Option.isSome(analyzer) && !__unparsed__.some((arg) => /^[-/](?:bl|binaryLogger)(?:[:=]|$)/iu.test(arg));
                                    const hasMaxCpu = [...switches, ...__unparsed__].some((arg) => /^[-/](?:m|maxcpucount)(?:[:=]|$)/iu.test(arg));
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
                                    <PropertyGroup>
                                        <BatchTargets Condition="'$(BatchTargets)' == ''">Build</BatchTargets>
                                    </PropertyGroup>
                                    <ItemGroup>
                                        <ProjectReference Include="$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)projects').Split('%0A'))" />
                                        <RestoreGraphProjectInputItems Include="@(ProjectReference)" />
                                    </ItemGroup>
                                    ${['Build', 'Rebuild', 'Clean', 'Publish', 'Pack'].map((target) => `<Target Name="${target}"><MSBuild Projects="@(ProjectReference)" Targets="${target === 'Build' ? '$(BatchTargets)' : target}" Properties="${properties}" BuildInParallel="true" /></Target>`).join('')}
                                    <Import Project="$(MSBuildToolsPath)/NuGet.targets" />
                                </Project>`,
                                    );
                                    const args = ['dotnet', verb, join(folder, 'batch.proj'), ...switches, ...(hasMaxCpu ? [] : [`-m:${cpuLimit}`]), ...(withCheck ? ['-check'] : []), ...(withBinlog ? [`-bl:${log}`] : []), ...__unparsed__] as const;
                                    const built = yield* run(args, { cwd: root, env: { DOTNET_EnableDiagnostics: '0' } }).pipe(
                                        Effect.map(({ stdout, stderr }) => Result.succeed([stdout, stderr].filter(String.isNonEmpty).join('\n'))),
                                        Effect.catchTag('ExitError', (error) => {
                                            const combined = [error.stdout, error.stderr].filter(String.isNonEmpty).join('\n') || error.message;
                                            return withBinlog ? fs.access(log).pipe(Effect.as(Result.fail(combined)), Effect.mapError(Function.constant(error))) : Effect.succeed(Result.fail(combined));
                                        }),
                                    );
                                    const output = Result.merge(built);
                                    return yield* Option.match(withBinlog ? analyzer : Option.none<string>(), {
                                        onNone: () => Effect.succeed(Array.map(group, ({ id }) => ({ task: id, result: { success: Result.isSuccess(built), terminalOutput: output } }))),
                                        onSome: Effect.fnUntraced(function* (analyzerPath) {
                                            const { stdout } = yield* run(['dotnet', analyzerPath, 'results', root, log], { cwd: root, env: { DOTNET_EnableDiagnostics: '0' } });
                                            const outcomes = yield* decodeOutcomes(stdout);
                                            const failed = outcomes.batchErrors || (Result.isFailure(built) && projects.every((project) => outcomes.projects[project]?.success === true) ? output : '');
                                            const results = Array.zipWith(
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
                                            yield* Effect.forEach(
                                                Array.zip(group, results).flatMap(([{ id, options }, { result }]) => (result.success ? [] : Array.fromNullishOr(options.artifacts).map((artifacts) => resolve(root, artifacts, 'logs', `${id.replaceAll(':', '.')}.binlog`)))),
                                                (kept) => fs.makeDirectory(dirname(kept), { recursive: true }).pipe(Effect.andThen(fs.copyFile(log, kept))),
                                                { discard: true },
                                            );
                                            return results;
                                        }),
                                    });
                                }, Effect.scoped),
                            ),
                            Stream.flattenIterable,
                        ),
                    ),
                );
            }),
            Stream.unwrap,
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
