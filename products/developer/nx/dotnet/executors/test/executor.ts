import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Cause, Config, Console, Effect, FileSystem, Option, Path, Schema } from 'effect';
import { restoreExecutor } from '#/executors/restore/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testExecutor = executor(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Project file, relative to the workspace root' }),
        configuration: Schema.NonEmptyString.annotate({ description: 'MSBuild configuration to test' }),
        resultsDirectory: Schema.NonEmptyString.annotate({ description: 'Crash and hang dump directory of this configuration, relative to the workspace root' }),
    }).annotate({ description: "Runs the project's Microsoft.Testing.Platform suites seeded from the task, replacing the dumps of the previous run" }),
    function* ({ configuration, project, resultsDirectory, __unparsed__ }, context) {
        const { root } = context;
        yield* restoreExecutor.prepare(context);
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
        yield* MsbuildAnalyzer.sdk(root).pipe(
            Effect.flatMap(({ cli }) => runProcess([...cli, 'test', '--project', projectFile, '--no-build', '--configuration', configuration, '--results-directory', stagedResults, '--results-directory-layout', 'per-module', ...__unparsed__], { cwd: path.dirname(projectFile), env: { TESTINGPLATFORM_PIPE_DIRECTORY: sockets }, stdout: 'inherit', stderr: 'inherit' })),
            Effect.onExit(() => publish),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testExecutor };
