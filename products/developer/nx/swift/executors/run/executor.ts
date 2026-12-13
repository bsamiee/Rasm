import { basename, dirname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Console, Effect, FileSystem, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [MODELS] --------------------------------------------------------------------------

const CrossDeviceCause = Schema.Struct({ code: Schema.Literal('EXDEV') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists' }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index, replaced by each run' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({ description: 'Runs invocations in order without NX_ variables and with git status.branch off, stopping at the first failure' }),
    function* ({ runs, results = [], sdk, dryRun, __unparsed__: words }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const stage = yield* fs.makeTempDirectoryScoped();
        const bundles = results.map((at, index) => ({ written: join(stage, `${index}.xcresult`), kept: resolve(root, at) }));
        const sdkFlags =
            sdk !== undefined && runs.some(([program]) => basename(program) === 'clang-tidy')
                ? yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                      concurrency: 'unbounded',
                  }).pipe(Effect.map((flags) => flags.flat()))
                : [];
        const inspecting = words.some((option) => option.startsWith('-show') || ['-list', '-usage', '-help', '-version', '-enumerate-tests'].includes(option));
        const invoked = ([program, ...args]: readonly [string, ...string[]], index: number) => {
            const bundle = bundles[index];
            const resultFlags = bundle === undefined ? [] : ['-resultBundlePath', dryRun ? bundle.kept : bundle.written];
            const compilerFlags = sdkFlags.length > 0 && basename(program) === 'clang-tidy' ? [...(args.includes('--') ? [] : ['--']), ...sdkFlags] : [];
            const products = ['-testProductsPath', join(stage, `${index}.xctestproducts`)];
            // A workspace refresh can invalidate Swift package test bundles between suites. Run the built plan independently.
            const steps =
                basename(program) === 'xcodebuild' && args[0] === 'test' && args.includes('-workspace') && !inspecting
                    ? [
                          ['build-for-testing', ...args.slice(1), ...products],
                          ['test-without-building', ...products, ...args.flatMap((flag, at) => (flag === '-destination' ? args.slice(at, at + 2) : []))],
                      ]
                    : [[...args, ...compilerFlags]];
            return Effect.forEach(
                steps,
                (step, phase) => {
                    const command = [program, ...step, ...words, ...resultFlags] as const;
                    return dryRun
                        ? Console.log(`would run: ${CommandLine.display(command)}`)
                        : Effect.andThen(phase > 0 && bundle !== undefined ? fs.remove(bundle.written, { recursive: true, force: true }) : Effect.void, runSanitized(command, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })).pipe(Effect.asVoid);
                },
                { discard: true },
            );
        };
        const execute = Effect.forEach(runs, invoked, { discard: true });
        yield* dryRun
            ? execute
            : Effect.forEach(bundles, ({ kept }) => fs.remove(kept, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true }).pipe(
                  Effect.andThen(execute),
                  Effect.ensuring(
                      Effect.forEach(
                          bundles,
                          ({ written, kept }) =>
                              fs.makeDirectory(dirname(kept), { recursive: true }).pipe(
                                  Effect.andThen(fs.rename(written, kept)),
                                  Effect.catchIf(
                                      ({ reason }) => reason._tag === 'Unknown' && Schema.is(CrossDeviceCause)(reason.cause),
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
