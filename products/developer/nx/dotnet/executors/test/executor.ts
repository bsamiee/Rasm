import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Cause, Config, Console, Effect, FileSystem, Function, Option, Path, Schema } from 'effect';
import which from 'which';
import { restoreExecutor } from '#/executors/restore/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testExecutor = executor(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Project file, relative to the workspace root' }),
        configuration: Schema.NonEmptyString.annotate({ description: 'MSBuild configuration to test' }),
        windows: Schema.optionalKey(Schema.Literals(['auto', 'only', 'off'])).annotate({ description: 'Run the Windows suite after the local suite when the guest runs, alone, or never' }),
        resultsDirectory: Schema.NonEmptyString.annotate({ description: 'Crash and hang dump directory of this configuration, relative to the workspace root' }),
    }).annotate({ description: "Runs the project's Microsoft.Testing.Platform suites seeded from the task, replacing the dumps of the previous run" }),
    function* ({ configuration, project, resultsDirectory, windows, __unparsed__ }, context) {
        const { root } = context;
        yield* windows === 'only' ? Effect.void : restoreExecutor.prepare(context);
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const projectFile = path.resolve(root, project);
        const reports = yield* Effect.fromOption(
            path.resolveWithin(root, resultsDirectory).pipe(Option.filter((resultsPath) => Option.isNone(path.resolveWithin(resultsPath, path.relative(resultsPath, projectFile))))),
            () => new Cause.NoSuchElementError(`Expected a report directory inside the workspace and separate from ${project}: ${resultsDirectory}`),
        );
        const directory = path.dirname(reports);
        yield* fs.makeDirectory(directory, { recursive: true });
        const stage = yield* fs.makeTempDirectoryScoped({ directory });
        const stagedResults = path.join(stage, 'results');
        yield* fs.makeDirectory(stagedResults);
        const sockets = yield* Option.match(yield* Config.option(Config.NonEmptyString('TESTINGPLATFORM_PIPE_DIRECTORY')), { onNone: () => fs.makeTempDirectoryScoped({ prefix: 'mtp-', ...(platform !== 'win32' && { directory: '/tmp' }) }), onSome: Effect.succeed });
        const publish = fs.rename(reports, path.join(stage, 'replaced')).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
            Effect.andThen(fs.rename(stagedResults, reports)),
            Effect.andThen(fs.glob('**/*.dmp', { root: reports })),
            Effect.tap((dumps) => Effect.forEach(dumps, (dump) => Console.log(`dump: ${path.join(resultsDirectory, dump)}`), { discard: true })),
        );
        const options = (mode: string, results: string) => ['--configuration', mode, '--results-directory', results, '--results-directory-layout', 'per-module', ...__unparsed__];
        const local = MsbuildAnalyzer.sdk(root).pipe(
            Effect.flatMap(({ cli }) => runProcess([...cli, 'test', '--project', projectFile, '--no-build', ...options(configuration, stagedResults)], { cwd: path.dirname(projectFile), env: { TESTINGPLATFORM_PIPE_DIRECTORY: sockets }, stdout: 'inherit', stderr: 'inherit' })),
            Effect.asVoid,
        );
        const guest = Effect.gen(function* () {
            const available = windows === 'only' || ((yield* Effect.promise(() => which('windows', { nothrow: true }))) !== null && (yield* runProcess(['windows', 'status'], { cwd: root })).stdout.trim() === 'running');
            const results = path.join(stagedResults, 'windows');
            const artifacts = path.join(root, '.artifacts', 'dotnet-windows');
            yield* available
                ? fs
                      .makeDirectory(artifacts, { recursive: true })
                      .pipe(Effect.andThen(fs.makeDirectory(results)), Effect.andThen(runProcess(['windows', 'run', root, 'dotnet', 'test', '--project', project, '--artifacts-path', artifacts, ...options('Headless', results)], { cwd: root, stdout: 'inherit', stderr: 'inherit' })))
                : Effect.void;
        });
        const suites = { only: [guest], auto: [local, guest], off: [local] }[windows ?? 'off'];
        yield* Effect.validate(suites, Function.identity, { discard: true }).pipe(Effect.onExit(() => publish));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testExecutor };
