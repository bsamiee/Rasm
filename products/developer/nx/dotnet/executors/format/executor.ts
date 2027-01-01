import { join, posix, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Formatter, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { restoreExecutor } from '#/executors/restore/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const formatExecutor = executor.batch(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Project file, relative to the workspace root' }),
        sources: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders and files the project compiles, relative to the workspace root, as the load holds every project it references' }),
        nested: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders of referenced projects inside its own, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet before the subject it formats' }),
        configuration: Schema.Struct({ name: Schema.NonEmptyString.annotate({ description: 'MSBuild configuration' }), projects: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Project files of the load declaring it, relative to the workspace root' }) })
            .annotate({ description: 'Configuration a named run evaluates the projects declaring it in, as every other project of the load keeps its own default' })
            .pipe(Schema.optionalKey),
    }).annotate({ description: 'Runs dotnet format over the batched projects of one command and every target framework of theirs in one workspace load, failing the projects its findings name' }),
    (tasks, context) =>
        Stream.fromIterable(Record.values(Array.groupBy(tasks, ({ options: { command, configuration, __unparsed__ }, project }) => Formatter.formatJson([command, configuration?.name, __unparsed__, Struct.pick(project.data.metadata ?? {}, ['compilerDependencies'])])))).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const { root } = context;
                    const fs = yield* FileSystem.FileSystem;
                    const { command, configuration, __unparsed__ } = Array.headNonEmpty(group).options;
                    const directory = yield* fs.makeTempDirectoryScoped();
                    const solution = yield* restoreExecutor.writeSolution(
                        directory,
                        group.map(({ options }) => ({ path: resolve(root, options.project) })),
                    );
                    const configurationVariables = yield* UndefinedOr.match(configuration, {
                        onUndefined: () => Effect.succeed({}),
                        onDefined: Effect.fnUntraced(function* ({ name }) {
                            const props = join(directory, 'configuration.props');
                            const declaring = Array.dedupe(group.flatMap(({ options }) => options.configuration?.projects ?? []));
                            const groups = declaring.map((file) => ({ name: 'PropertyGroup', attributes: { Condition: `'$(MSBuildProjectFullPath)' == '${MsbuildAnalyzer.escapeMSBuild(resolve(root, file))}'` }, children: [{ name: 'Configuration', attributes: {}, children: [name] }] }));
                            yield* fs.writeFileString(props, yield* MsbuildAnalyzer.encodeXml({ name: 'Project', attributes: {}, children: groups }));
                            return { CustomBeforeDirectoryBuildProps: props };
                        }),
                    });
                    const nested = Array.difference(
                        group.flatMap(({ options }) => options.nested),
                        group.map(({ options }) => `${posix.dirname(options.project)}/`),
                    );
                    const flags = new Set([...command, ...__unparsed__].flatMap((word) => word.split(/[:=]/v, 1)));
                    const scope = flags.has('--include') ? [] : ['--include', ...Array.dedupe(group.flatMap(({ options }) => options.sources)), ...(nested.length > 0 ? ['--exclude', ...nested] : [])];
                    const verbosity = flags.has('--verbosity') || flags.has('-v') ? [] : ['--verbosity', 'diagnostic'];
                    const execution = yield* runProcess([...(yield* MsbuildAnalyzer.sdk(root)).cli, ...command, solution, '--no-restore', ...verbosity, ...scope, ...__unparsed__], {
                        cwd: root,
                        env: { ...MsbuildAnalyzer.environment, ...configurationVariables, TMPDIR: directory },
                        accepts: ({ status }) => status._tag === 'Exited',
                    });
                    const owners = Array.map(group, ({ id, options }) => ({ id, suffix: `[${resolve(root, options.project)}]` }));
                    const findings = Map.groupBy(new Set(String.linesIterator(execution.stderr)).values().filter(String.hasNonWhitespace), (line) => owners.find(({ suffix }) => line.endsWith(suffix))?.id);
                    const isolated = findings.size > 0 && !findings.has(undefined);
                    const success = execution.hasExitCode(0) && (findings.size === 0 || (isolated && !flags.has('--verify-no-changes')));
                    const shared = findings.get(undefined) ?? (success || isolated ? [] : [execution.stdout.trim() || execution.toError().message]);
                    yield* owners.length > 1 && shared.length > 0 ? Console.error(shared.join('\n')) : Effect.void;
                    return owners.map(({ id }) => ({ task: id, result: { success: success || (isolated && !findings.has(id)), terminalOutput: [...(findings.get(id) ?? []), ...(owners.length > 1 ? [] : shared)].join('\n') } }));
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
            Stream.onStart(restoreExecutor.prepare(context, undefined, tasks)),
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { formatExecutor };
