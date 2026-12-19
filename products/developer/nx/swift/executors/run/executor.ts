import { basename, dirname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Console, Effect, FileSystem, Schema, Sink, Stdio, Stream } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists, run in order, continuing past failures in test and benchmark suites' }),
        checks: executor.defaulted(Schema.String.pipe(Schema.NonEmptyArray, Schema.Array), [], 'Invocations run in order after successful prerequisites, collecting all failures'),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index over runs then checks, replaced by each run' }),
        stage: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Folder Xcode leaves unwatched, on the volume of the results paths, where xcodebuild writes each result bundle before it moves to its results path, the folder of that path when absent' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        log: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative file receiving the standard output of every xcodebuild invocation beside the terminal, emptied before the first run' }),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({ description: 'Runs prerequisites in order without NX_ variables and with git status.branch off, collecting all failures across independent tests and checks' }),
    function* ({ runs, checks, results = [], stage, sdk, log, dryRun, __unparsed__: unparsed }, { root, launch }) {
        const fs = yield* FileSystem.FileSystem;
        const terminal = (yield* Stdio.Stdio).stdout({ endOnDone: false });
        const logged = Array.fromNullishOr(log).map((at) => resolve(root, at));
        const bundles = yield* Effect.forEach(results, (at, index) => {
            const kept = resolve(root, at);
            const staging = resolve(root, stage ?? dirname(kept));
            return dryRun
                ? Effect.succeed({ written: kept, kept })
                : Effect.forEach(Array.dedupe([dirname(kept), staging]), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true }).pipe(
                      Effect.andThen(fs.makeTempDirectoryScoped({ directory: staging })),
                      Effect.map((scoped) => ({ written: join(scoped, `${index}.xcresult`), kept })),
                  );
        });
        const sdkFlags =
            sdk !== undefined && [...runs, ...checks].some(([program]) => basename(program) === 'clang-tidy')
                ? (yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                      concurrency: 'unbounded',
                  })).flat()
                : [];
        const invocation = Effect.fnUntraced(function* ([program, ...args]: Array.NonEmptyReadonlyArray<string>, index: number) {
            const bundle = bundles[index];
            const resultFlags = bundle === undefined ? [] : ['-resultBundlePath', bundle.written];
            const compilerFlags = sdkFlags.length > 0 && basename(program) === 'clang-tidy' ? [...(args.includes('--') ? [] : ['--']), ...sdkFlags] : [];
            const output = Array.match(basename(program) === 'xcodebuild' ? logged : [], {
                onEmpty: () => 'inherit' as const,
                onNonEmpty: ([at]) =>
                    fs.sink(at, { flag: 'a' }).pipe(
                        Sink.mapInputEffect((chunk: Uint8Array) => Stream.run(Stream.succeed(chunk), terminal).pipe(Effect.as(chunk))),
                        Sink.as(new Uint8Array()),
                    ),
            });
            const command = [program, ...args, ...compilerFlags, ...unparsed, ...resultFlags] as const;
            yield* dryRun ? Console.log(`would run: ${CommandLine.display(command)}`) : runSanitized(command, { cwd: root, stdin: 'inherit', stdout: output, stderr: 'inherit' });
        });
        const execute = launch?.channels === undefined
            ? Effect.forEach(runs, invocation, { discard: true }).pipe(Effect.andThen(Effect.validate(checks, (argv, at) => invocation(argv, runs.length + at), { discard: true })))
            : Effect.validate([...runs, ...checks], invocation, { discard: true });
        yield* dryRun
            ? execute
            : Effect.all([Effect.forEach(bundles, ({ kept }) => fs.remove(kept, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true }), Effect.forEach(logged, (at) => fs.makeDirectory(dirname(at), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(at, ''))), { discard: true })], {
                  concurrency: 'unbounded',
                  discard: true,
              }).pipe(Effect.andThen(execute), Effect.ensuring(Effect.forEach(bundles, ({ written, kept }) => fs.rename(written, kept).pipe(Effect.when(fs.exists(written))), { discard: true }).pipe(Effect.orDie)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
