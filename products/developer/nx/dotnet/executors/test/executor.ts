import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Cause, Config, Console, Effect, FileSystem, Option, Path, Schema } from 'effect';

import { restore } from '#/executors/restore/executor';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runTests = executor(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Project file, relative to the workspace root' }),
        configuration: Schema.NonEmptyString.annotate({ description: 'MSBuild configuration to test' }),
        resultsDirectory: Schema.NonEmptyString.annotate({ description: 'Crash and hang dump directory of this configuration, relative to the workspace root' }),
    }).annotate({ description: "Runs the project's Microsoft.Testing.Platform suites seeded from the task, replacing the dumps of the previous run" }),
    function* ({ configuration, project, resultsDirectory, __unparsed__ }, context) {
        const { root } = context;
        yield* restore.prepare(context);
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const projectFile = path.resolve(root, project);
        const reports = yield* Effect.fromOption(
            path.resolveWithin(root, resultsDirectory).pipe(Option.filter((at) => Option.isNone(path.resolveWithin(at, path.relative(at, projectFile))))),
            () => new Cause.NoSuchElementError(`Expected a report directory inside the workspace and separate from ${project}: ${resultsDirectory}`),
        );
        const directory = path.dirname(reports);
        yield* fs.makeDirectory(directory, { recursive: true });
        const stage = yield* fs.makeTempDirectoryScoped({ directory });
        const written = path.join(stage, 'results');
        yield* fs.makeDirectory(written);
        const sockets = yield* Option.match(yield* Config.option(Config.NonEmptyString('TESTINGPLATFORM_PIPE_DIRECTORY')), { onNone: () => fs.makeTempDirectoryScoped({ prefix: 'mtp-', ...(platform !== 'win32' && { directory: '/tmp' }) }), onSome: Effect.succeed });
        const publish = fs.rename(reports, path.join(stage, 'replaced')).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
            Effect.andThen(fs.rename(written, reports)),
            Effect.andThen(fs.glob('**/*.dmp', { root: reports })),
            Effect.tap((dumps) => Effect.forEach(dumps, (dump) => Console.log(`dump: ${path.join(resultsDirectory, dump)}`), { discard: true })),
        );
        yield* runProcess(['dotnet', 'test', '--project', projectFile, '--no-build', '--configuration', configuration, '--results-directory', written, '--results-directory-layout', 'per-module', ...__unparsed__], {
            cwd: path.dirname(projectFile),
            env: { TESTINGPLATFORM_PIPE_DIRECTORY: sockets },
            stdout: 'inherit',
            stderr: 'inherit',
        }).pipe(Effect.onExit(() => publish));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
