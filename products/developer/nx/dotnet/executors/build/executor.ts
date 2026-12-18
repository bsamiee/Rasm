import { dirname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { MSBuild } from '@rasm/nx/msbuild';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, Equal, FileSystem, Function, Option, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';

// --- [CONSTANTS] ----------------------------------------------------------------------

const CPU_SWITCH = /^(?:--?|\/)(?:m|maxcpucount)(?=[:=]|$)/iv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const joinLines = (...parts: readonly string[]) => parts.filter(String.isNonEmpty).join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

const build = executor.batch(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet, its verb first' }),
        outputs: executor.outputs,
        buildProjectReferences: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Whether MSBuild builds referenced projects within each batch' }),
        artifacts: Schema.optionalKey(Schema.String).annotate({ description: 'MSBuild ArtifactsPath of the project, relative to the workspace root, whose logs folder keeps the binary log of a failed task' }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents' }),
    }).annotate({ description: 'Runs a dotnet verb, or the MSBuild target -t names, over batched projects of one command in one MSBuild run, each decided by the binary log' }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const ordered = Reach(
            tasks,
            tasks.flatMap((task) => (taskGraph?.dependencies[task.id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id)).map((source) => [source, task] as const))),
        ).topo();
        const batches = Array.reduce(ordered, Array.empty<Array.NonEmptyReadonlyArray<(typeof tasks)[number]>>(), (grouped, task) => {
            const required = new Set((taskGraph?.dependencies[task.id] ?? []).map(Struct.get('id')));
            const after = grouped.findLastIndex((group) => group.some(({ id }) => required.has(id)));
            const key = Struct.omit(task.options, ['project', 'outputs', 'artifacts']);
            const at = grouped.findIndex((group, index) => (index > after || (index === after && key.buildProjectReferences !== false)) && Equal.equals(Struct.omit(Array.headNonEmpty(group).options, ['project', 'outputs', 'artifacts']), key));
            return Option.getOrElse(Array.modify(grouped, at, Array.append(task)), () => [...grouped, Array.of(task)]);
        });
        return Effect.gen(function* () {
            const { enableBinlog, maxCpuCount } = yield* Effect.all({ enableBinlog: Config.Boolean('NX_DOTNET_BINLOG').pipe(Config.option), maxCpuCount: Config.schema(Schema.Int.check(Schema.isGreaterThan(0)), 'NX_DOTNET_MAX_CPU_COUNT').pipe(Config.option) });
            const wantsBinlog = (group: (typeof batches)[number]) => {
                const { command, __unparsed__ } = Array.headNonEmpty(group).options;
                return Option.getOrElse(enableBinlog, () => group.length > 1 || __unparsed__.length > 0) && ![...command, ...__unparsed__].some((arg) => /^(?:--?|\/)(?:binarylogger|bl)(?=[:=]|$)/iv.test(arg));
            };
            const analyzer = batches.some((group) => group.length > 1 && wantsBinlog(group)) ? yield* MSBuild.results(root) : undefined;
            const execute = Effect.fnUntraced(function* (group: (typeof batches)[number]) {
                const fs = yield* FileSystem.FileSystem;
                const projects = Array.map(group, ({ options }) => resolve(root, options.project));
                const {
                    command: [verb, ...switches],
                    solution = {},
                    buildProjectReferences,
                    __unparsed__,
                } = Array.headNonEmpty(group).options;
                const capture = wantsBinlog(group);
                const read = capture && group.length > 1 ? analyzer : undefined;
                const direct = group.length === 1 && Struct.keys(solution).length === 0;
                const directory = yield* !direct || capture ? fs.makeTempDirectoryScoped() : Effect.undefined;
                const log = capture && directory !== undefined ? join(directory, 'batch.binlog') : undefined;
                const cpu = Option.toArray(maxCpuCount)
                    .filter(() => ![...switches, ...__unparsed__].some((arg) => CPU_SWITCH.test(arg)))
                    .map((count) => `-m:${count}`);
                const entry = direct || directory === undefined ? undefined : join(directory, 'batch.proj');
                yield* UndefinedOr.match(entry, {
                    onUndefined: () => Effect.void,
                    onDefined: Effect.fnUntraced(function* (batch) {
                        const folder = dirname(batch);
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
                            batch,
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
                    }),
                });
                const references = Array.fromNullishOr(buildProjectReferences).map((enabled) => `-p:BuildProjectReferences=${enabled}`);
                const args = ['dotnet', verb, entry ?? Array.headNonEmpty(projects), ...switches, ...references, ...cpu, ...(log === undefined ? [] : [`-bl:${log}`]), ...__unparsed__] as const;
                const built = yield* run(args, { cwd: root, env: { DOTNET_EnableDiagnostics: '0' } }).pipe(
                    Effect.map(({ stdout, stderr }) => Result.succeed(joinLines(stdout, stderr))),
                    Effect.catchTag('ExitError', (error) => {
                        const combined = joinLines(error.stdout, error.stderr) || error.message;
                        return log === undefined ? Effect.succeed(Result.fail(combined)) : fs.access(log).pipe(Effect.as(Result.fail(combined)), Effect.mapError(Function.constant(error)));
                    }),
                );
                const output = Result.merge(built);
                const results = yield* UndefinedOr.match(log === undefined || read === undefined ? undefined : ([read, log] as const), {
                    onUndefined: () => Effect.succeed(Array.map(group, ({ id }) => ({ task: id, result: { success: Result.isSuccess(built), terminalOutput: output } }))),
                    onDefined: Effect.fnUntraced(function* ([readLog, file]) {
                        const outcomes = yield* readLog(file);
                        const failed = outcomes.batchErrors || (Result.isFailure(built) && projects.every((project) => outcomes.projects[project]?.success === true) ? output : '');
                        return Array.zipWith(group, projects, ({ id }, project) => {
                            const outcome = outcomes.projects[project];
                            return { task: id, result: String.isNonEmpty(failed) ? { ...outcome, success: false, terminalOutput: joinLines(outcome?.terminalOutput ?? '', failed) } : (outcome ?? { success: false, terminalOutput: output }) };
                        });
                    }),
                });
                yield* UndefinedOr.match(log, {
                    onUndefined: () => Effect.void,
                    onDefined: (file) =>
                        Effect.forEach(
                            Array.zip(group, results).flatMap(([{ id, options }, { result }]) => (result.success ? [] : Array.fromNullishOr(options.artifacts).map((artifacts) => resolve(root, artifacts, 'logs', `${id.replaceAll(':', '.')}.binlog`)))),
                            (kept) => fs.makeDirectory(dirname(kept), { recursive: true }).pipe(Effect.andThen(fs.copyFile(file, kept))),
                            { discard: true },
                        ),
                });
                return results;
            }, Effect.scoped);
            return Stream.fromIterable(batches).pipe(
                Stream.mapAccumEffect(
                    () => new Set<string>(),
                    Effect.fnUntraced(function* (failed, batch) {
                        const [ready, skipped] = Array.partition(batch, (task) => ((taskGraph?.dependencies[task.id] ?? []).some(({ id }) => failed.has(id)) ? Result.fail(task) : Result.succeed(task)));
                        const ran = Array.isReadonlyArrayNonEmpty(ready) ? yield* execute(ready) : [];
                        const results = [...ran, ...skipped.map(({ id }) => ({ task: id, result: { success: false, status: 'skipped' as const, terminalOutput: '' } }))];
                        return [failed.union(new Set(results.filter(({ result }) => !result.success).map(Struct.get('task')))), results] as const;
                    }),
                ),
            );
        }).pipe(Stream.unwrap);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
