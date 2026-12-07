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

const orderTasks = <T extends { readonly id: string }>(tasks: readonly T[], dependencies: Readonly<Record<string, readonly { readonly id: string }[]>> | undefined): readonly T[] => {
    if (dependencies === undefined || tasks.length < 2) {
        return tasks;
    }
    const byId = new Map(tasks.map((task) => [task.id, task] as const));
    const visit = (state: { readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] }, task: T): { readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] } => {
        if (state.seen.has(task.id)) {
            return state;
        }
        const deps = Array.getSomes((dependencies[task.id] ?? []).map(({ id }) => Option.fromUndefinedOr(byId.get(id))));
        const after = deps.reduce(visit, { seen: state.seen.union(new Set([task.id])), ordered: state.ordered });
        return { seen: after.seen, ordered: [...after.ordered, task] };
    };
    return tasks.reduce<{ readonly seen: ReadonlySet<string>; readonly ordered: readonly T[] }>(visit, { seen: new Set(), ordered: [] }).ordered;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor.batch(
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
        const groups = orderTasks(tasks, taskGraph?.dependencies).reduce<readonly Array.NonEmptyReadonlyArray<(typeof tasks)[number]>[]>((ordered, task) => {
            const required = Array.map(taskGraph?.dependencies[task.id] ?? [], Struct.get('id'));
            const after = ordered.findLastIndex((group) => Array.intersection(required, Array.map(group, Struct.get('id'))).length > 0);
            const at = ordered.findIndex(([{ options }], index) => index >= after && Equal.equals(Struct.omit(options, ['project', 'outputs']), Struct.omit(task.options, ['project', 'outputs'])));
            return Option.getOrElse(Array.modify(ordered, at, Array.append(task)), () => [...ordered, [task]]);
        }, []);
        return Stream.fromIterable(groups).pipe(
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
                    if (configurations.length > 0) {
                        const events = Stream.fromIterable(Xml.toEvents({ name: 'SolutionConfiguration', attributes: {}, children: configurations }));
                        yield* events.pipe(Stream.pipeThroughChannel(Xml.encode()), Stream.run(fs.sink(path.join(folder, 'solution'))));
                    }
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
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
