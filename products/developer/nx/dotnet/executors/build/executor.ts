import { fileURLToPath } from 'node:url';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Effect, Equal, FileSystem, Function, Option, Path, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

const Outcomes = Schema.fromJsonString(
    Schema.Struct({
        projects: Schema.Record(Schema.String, Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite })),
        batchErrors: Schema.String,
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

const ANALYZER = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const orderTasks = <T extends { readonly id: string }>(tasks: readonly T[], dependencies: Record.ReadonlyRecord<string, readonly { readonly id: string }[]> | undefined): readonly T[] => {
    const sort = (depMap: Record.ReadonlyRecord<string, readonly { readonly id: string }[]>) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const visitUnseen = (state: { readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] }, task: T): { readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] } => {
            const after = Array.getSomes((depMap[task.id] ?? []).map(({ id }) => Option.fromUndefinedOr(byId.get(id)))).reduce(visit, { seen: state.seen.union(new Set([task.id])), ordered: state.ordered });
            return { seen: after.seen, ordered: [...after.ordered, task] };
        };
        const visit = (state: { readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] }, task: T): { readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] } => (state.seen.has(task.id) ? state : visitUnseen(state, task));
        return tasks.reduce<{ readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] }>(visit, { seen: new Set(), ordered: [] }).ordered;
    };
    return dependencies === undefined || tasks.length < 2 ? tasks : sort(dependencies);
};

const groupTasks = <T extends { readonly id: string; readonly options: { readonly project: string; readonly outputs?: readonly string[] } }>(tasks: readonly T[], dependencies: Record.ReadonlyRecord<string, readonly { readonly id: string }[]> | undefined): readonly Array.NonEmptyReadonlyArray<T>[] =>
    orderTasks(tasks, dependencies).reduce<readonly Array.NonEmptyReadonlyArray<T>[]>((ordered, task) => {
        const required = Array.map(dependencies?.[task.id] ?? [], Struct.get('id'));
        const after = ordered.findLastIndex((group) => Array.intersection(required, Array.map(group, Struct.get('id'))).length > 0);
        const at = ordered.findIndex(([{ options }], index) => index >= after && Equal.equals(Struct.omit(options, ['project', 'outputs']), Struct.omit(task.options, ['project', 'outputs'])));
        return Option.getOrElse(Array.modify(ordered, at, Array.append(task)), () => [...ordered, [task]]);
    }, []);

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
    (tasks, { root, taskGraph }) =>
        Stream.fromIterable(groupTasks(tasks, taskGraph?.dependencies)).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
                    const folder = yield* fs.makeTempDirectoryScoped();
                    const [file, log] = [path.join(folder, 'batch.proj'), path.join(folder, 'batch.binlog')];
                    const projects = Array.map(group, ({ options }) => path.resolve(root, options.project));
                    const { command, solution = {}, __unparsed__: words } = Array.headNonEmpty(group).options;
                    const [verb, ...switches] = command;
                    yield* fs.writeFileString(path.join(folder, 'projects'), projects.join('\n'));
                    const configurations = Record.collect(solution, (project, configuration) => ({ name: 'ProjectConfiguration', attributes: { Project: project, AbsolutePath: path.resolve(root, project) }, children: [configuration] }));
                    yield* Array.match(configurations, {
                        onEmpty: () => Effect.void,
                        onNonEmpty: (children) => Stream.fromIterable(Xml.toEvents({ name: 'SolutionConfiguration', attributes: {}, children })).pipe(Stream.pipeThroughChannel(Xml.encode()), Stream.run(fs.sink(path.join(folder, 'solution')))),
                    });
                    const properties = configurations.length > 0 ? `CurrentSolutionConfigurationContents=$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)solution'))` : '';
                    yield* fs.writeFileString(
                        file,
                        `<Project>
                            <ItemGroup>
                                <ProjectReference Include="$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory)projects').Split('%0A'))" />
                                <RestoreGraphProjectInputItems Include="@(ProjectReference)" />
                            </ItemGroup>
                            ${['Build', 'Rebuild', 'Clean', 'Publish', 'Pack'].map((target) => `<Target Name="${target}"><MSBuild Projects="@(ProjectReference)" Targets="${target}" Properties="${properties}" BuildInParallel="true" /></Target>`).join('')}
                            <Import Project="$(MSBuildToolsPath)/NuGet.targets" />
                        </Project>`,
                    );
                    const built = yield* run(['dotnet', verb, file, ...switches, '-warnAsError', `-bl:${log}`, ...words], { cwd: root }).pipe(
                        Effect.map(({ stdout, stderr }) => Result.succeed([stdout, stderr].filter(String.isNonEmpty).join('\n'))),
                        Effect.catchTag('ExitError', (error) => fs.access(log).pipe(Effect.as(Result.fail([error.stdout, error.stderr].filter(String.isNonEmpty).join('\n') || error.message)), Effect.mapError(Function.constant(error)))),
                    );
                    const { stdout } = yield* run(['dotnet', ANALYZER, 'results', root, log], { cwd: root, env: { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1' } });
                    const { projects: outcomes, batchErrors } = yield* Schema.decodeEffect(Outcomes)(stdout);
                    const output = Result.merge(built);
                    const unattributed = Result.isFailure(built) && projects.every((project) => outcomes[project]?.success === true);
                    const batchOutput = batchErrors || (unattributed ? output : '');
                    return Iterator.zip([group, projects])
                        .map(([{ id: task }, project]) => {
                            const outcome = outcomes[project];
                            const result = String.isNonEmpty(batchOutput) ? { ...outcome, success: false, terminalOutput: [outcome?.terminalOutput ?? '', batchOutput].filter(String.isNonEmpty).join('\n') } : (outcome ?? { success: false, terminalOutput: output });
                            return { task, result };
                        })
                        .toArray();
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildDotnet };
