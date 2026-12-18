import { basename, dirname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Console, Effect, FileSystem, Option, Schema, Sink, Stdio, Stream } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [MODELS] --------------------------------------------------------------------------

const isCrossDevice = Schema.is(Schema.Struct({ code: Schema.Literal('EXDEV') }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists, run in order up to the first failure' }),
        checks: executor.defaulted(Schema.String.pipe(Schema.NonEmptyArray, Schema.Array), [], 'Invocations as argument lists run in order once every run succeeds, each past a failure, failing with each failure once all finish'),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index over runs then checks, replaced by each run' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        log: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative file receiving the standard output of every xcodebuild invocation beside the terminal, emptied before the first run' }),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({ description: 'Runs invocations in order without NX_ variables and with git status.branch off, stopping at the first failed run, then every check, failing with each failed check' }),
    function* ({ runs, checks, results = [], sdk, log, dryRun, __unparsed__: unparsed }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const terminal = (yield* Stdio.Stdio).stdout({ endOnDone: false });
        const stage = yield* fs.makeTempDirectoryScoped();
        const logged = Array.fromNullishOr(log).map((at) => resolve(root, at));
        const bundles = results.map((at, index) => ({ written: join(stage, `${index}.xcresult`), kept: resolve(root, at) }));
        const sdkFlags =
            sdk !== undefined && [...runs, ...checks].some(([program]) => basename(program) === 'clang-tidy')
                ? (yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                      concurrency: 'unbounded',
                  })).flat()
                : [];
        const invocation = Effect.fnUntraced(function* ([program, ...args]: Array.NonEmptyReadonlyArray<string>, index: number) {
            const bundle = bundles[index];
            const resultFlags = bundle === undefined ? [] : ['-resultBundlePath', dryRun ? bundle.kept : bundle.written];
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
        const execute = Effect.forEach(runs, invocation, { discard: true }).pipe(Effect.andThen(Effect.validate(checks, (argv, at) => invocation(argv, runs.length + at), { discard: true })));
        yield* dryRun
            ? execute
            : Effect.all([Effect.forEach(bundles, ({ kept }) => fs.remove(kept, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true }), Effect.forEach(logged, (at) => fs.makeDirectory(dirname(at), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(at, ''))), { discard: true })], {
                  concurrency: 'unbounded',
                  discard: true,
              }).pipe(
                  Effect.andThen(execute),
                  Effect.ensuring(
                      Effect.forEach(
                          bundles,
                          ({ written, kept }) =>
                              fs.makeDirectory(dirname(kept), { recursive: true }).pipe(
                                  Effect.andThen(fs.rename(written, kept)),
                                  Effect.catchIf(
                                      ({ reason }) => reason._tag === 'Unknown' && isCrossDevice(reason.cause),
                                      () => fs.copy(written, kept).pipe(Effect.andThen(fs.remove(written, { recursive: true, force: true }))),
                                  ),
                                  Effect.when(fs.exists(written)),
                              ),
                          { discard: true },
                      ).pipe(Effect.orDie),
                  ),
              );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
