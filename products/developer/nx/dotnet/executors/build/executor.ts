import { dirname, join, parse, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { MSBuild } from '@rasm/nx/msbuild';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, DateTime, Effect, Equal, FileSystem, Function, Option, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const SWITCHES = { check: /^(?:--?|\/)(?:check|mt|multithreaded)(?=[:=]|$)/iv, cpu: /^(?:--?|\/)(?:m|maxcpucount)(?=[:=]|$)/iv, log: /^(?:--?|\/)(?:binarylogger|bl)(?=[:=]|$)/iv };

// --- [OPERATIONS] ----------------------------------------------------------------------

const joinLines = (...parts: readonly string[]) => parts.filter(String.isNonEmpty).join('\n');

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor.batch(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet, its verb first' }),
        outputs: executor.outputs,
        buildProjectReferences: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Whether MSBuild builds referenced projects within each batch' }),
        artifacts: Schema.optionalKey(Schema.String).annotate({ description: 'MSBuild ArtifactsPath of the project, relative to the workspace root, whose logs folder keeps the binary log of each failed or recorded run' }),
        solution: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: 'Configuration|Platform of each project file the build reaches, passed as CurrentSolutionConfigurationContents' }),
    }).annotate({ description: 'Runs a dotnet verb, or the MSBuild target -t names, over batched projects of one command in one MSBuild run ordered by their dependencies, each decided by the binary log' }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const needs = ({ id }: (typeof tasks)[number]) => (taskGraph?.dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(byId.get(dependency.id)));
        const ordered = Reach(
            tasks,
            tasks.flatMap((task) => needs(task).map((source) => [source, task] as const)),
        ).topo();
        const shared = ({ options }: (typeof tasks)[number]) => Struct.omit(options, ['project', 'outputs', 'artifacts']);
        return Effect.gen(function* () {
            const { recorded, maxCpuCount } = yield* Effect.all({ recorded: Config.Boolean('NX_DOTNET_BINLOG').pipe(Config.option), maxCpuCount: MSBuild.maxCpuCount });
            const analyzer = yield* Effect.cached(MSBuild.results(root));
            const execute = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof tasks)[number]>) {
                const fs = yield* FileSystem.FileSystem;
                const projects = Array.map(group, ({ options }) => resolve(root, options.project));
                const {
                    command: [verb, ...switches],
                    solution = {},
                    buildProjectReferences,
                    artifacts,
                    __unparsed__,
                } = Array.headNonEmpty(group).options;
                const stated = (pattern: RegExp) => [...switches, ...__unparsed__].some((arg) => pattern.test(arg));
                const profiled = Option.contains(recorded, true);
                const directory = yield* fs.makeTempDirectoryScoped();
                const log = Option.getOrElse(recorded, () => group.length > 1 || __unparsed__.length > 0) && !stated(SWITCHES.log) ? join(directory, 'build.binlog') : undefined;
                const contents = yield* Array.match(
                    Record.collect(solution, (project, configuration) => ({ name: 'ProjectConfiguration', attributes: { Project: project, AbsolutePath: resolve(root, project) }, children: [configuration] })),
                    { onEmpty: () => Effect.succeed({}), onNonEmpty: (children) => Stream.fromIterable(Xml.toEvents({ name: 'SolutionConfiguration', attributes: {}, children })).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.map((CurrentSolutionConfigurationContents) => ({ CurrentSolutionConfigurationContents }))) },
                );
                const entry = join(directory, 'batch.proj');
                const waves = Record.toEntries(
                    Array.groupBy(
                        Array.zip(
                            Array.reduce(group, Array.empty<number>(), (held, task) => [...held, 1 + Math.max(0, ...needs(task).flatMap((source) => Array.fromNullishOr(held[group.indexOf(source)])))]),
                            projects,
                        ),
                        ([wave]) => `${wave}`,
                    ),
                );
                yield* group.length === 1
                    ? Effect.void
                    : Effect.andThen(
                          Effect.forEach(waves, ([wave, members]) => fs.writeFileString(join(directory, `${wave}.projects`), members.map(([, project]) => project).join('\n')), { discard: true }),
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
                      );
                const args = [
                    'dotnet',
                    verb,
                    group.length === 1 ? Array.headNonEmpty(projects) : entry,
                    ...switches,
                    ...Array.fromNullishOr(buildProjectReferences).map((enabled) => `-p:BuildProjectReferences=${enabled}`),
                    ...(stated(SWITCHES.check) ? [] : ['-check', '-mt:false']),
                    ...(stated(SWITCHES.cpu) ? [] : Option.toArray(maxCpuCount).map((count) => `-m:${count}`)),
                    ...(profiled ? ['-p:ReportAnalyzer=true'] : []),
                    ...(log === undefined ? [] : [`-bl:${log}`]),
                    ...__unparsed__,
                ] as const;
                const built = yield* run(args, { cwd: root, env: { DOTNET_EnableDiagnostics: '0', ...contents } }).pipe(
                    Effect.map(({ stdout, stderr }) => Result.succeed(joinLines(stdout, stderr))),
                    Effect.catchTag('ExitError', (error) => {
                        const combined = joinLines(error.stdout, error.stderr) || error.message;
                        return log === undefined ? Effect.succeed(Result.fail(combined)) : fs.access(log).pipe(Effect.as(Result.fail(combined)), Effect.mapError(Function.constant(error)));
                    }),
                );
                const output = Result.merge(built);
                const results = yield* log === undefined || group.length === 1
                    ? Effect.succeed(Array.map(group, ({ id }) => ({ task: id, result: { success: Result.isSuccess(built), terminalOutput: output } })))
                    : Effect.gen(function* () {
                          const outcomes = yield* (yield* analyzer)(log);
                          const unexplained = outcomes.batchErrors || (Result.isFailure(built) && projects.every((project) => outcomes.projects[project]?.success !== false) ? output : '');
                          return Array.zip(group, projects).flatMap(([{ id }, project]) => {
                              const outcome = outcomes.projects[project];
                              return String.isNonEmpty(unexplained)
                                  ? [{ task: id, result: { ...outcome, success: false, terminalOutput: joinLines(outcome?.terminalOutput ?? '', unexplained) } }]
                                  : Array.fromNullishOr(outcome).map((reached) => ({ task: id, result: { ...reached, terminalOutput: reached.success ? reached.terminalOutput : reached.terminalOutput || output } }));
                          });
                      });
                const kept = Array.findFirst(group, ({ id }) => profiled || results.some(({ task, result }) => task === id && !result.success));
                yield* Option.match(Option.all({ task: kept, log: Option.fromUndefinedOr(log), artifacts: Option.fromUndefinedOr(artifacts) }), {
                    onNone: () => Effect.void,
                    onSome: Effect.fnUntraced(function* (found) {
                        const { id, options } = found.task;
                        const attempt = DateTime.formatIso(yield* DateTime.now).replaceAll(/[\-.:]/gv, '');
                        const path = resolve(root, found.artifacts, 'logs', parse(options.project).name, `${id.split(':').slice(1).join('.')}.${attempt}.binlog`);
                        yield* fs.makeDirectory(dirname(path), { recursive: true });
                        yield* fs.copyFile(found.log, path);
                        yield* Console.log(`binary log: ${path}`);
                    }),
                });
                return results;
            }, Effect.scoped);
            return Stream.paginate(
                { remaining: ordered, failed: new Set<string>() },
                Effect.fnUntraced(function* ({ remaining, failed }) {
                    const [ready, skipped] = Array.partition(remaining, (task) => (needs(task).some(({ id }) => failed.has(id)) ? Result.fail(task) : Result.succeed(task)));
                    const pending = new Set(remaining);
                    const group = Array.reduce(ready, Array.empty<(typeof tasks)[number]>(), (held, task) => (Equal.equals(shared(held[0] ?? task), shared(task)) && needs(task).every((source) => !pending.has(source) || held.includes(source)) ? [...held, task] : held));
                    const ran = Array.isReadonlyArrayNonEmpty(group) ? yield* execute(group) : [];
                    const results = [...ran, ...skipped.map(({ id }) => ({ task: id, result: { success: false, status: 'skipped' as const, terminalOutput: '' } }))];
                    const reached = new Set(results.map(Struct.get('task')));
                    return [results, Option.liftPredicate({ remaining: remaining.filter(({ id }) => !reached.has(id)), failed: failed.union(new Set(results.filter(({ result }) => !result.success).map(Struct.get('task')))) }, (state) => state.remaining.length > 0)] as const;
                }),
            );
        }).pipe(Stream.unwrap);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
