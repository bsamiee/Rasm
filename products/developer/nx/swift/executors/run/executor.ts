import { dirname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Console, Effect, FileSystem, type PlatformError, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { runCommand } from '#/command';

// --- [MODELS] --------------------------------------------------------------------------

const CrossDeviceCause = Schema.Struct({ code: Schema.Literal('EXDEV') });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCrossDevice = (error: PlatformError.PlatformError) => error.reason._tag === 'Unknown' && Schema.is(CrossDeviceCause)(error.reason.cause);

const moveBundle = (fs: FileSystem.FileSystem, written: string, kept: string) =>
    fs.makeDirectory(dirname(kept), { recursive: true }).pipe(Effect.andThen(fs.rename(written, kept).pipe(Effect.catchIf(isCrossDevice, () => fs.copy(written, kept).pipe(Effect.andThen(fs.remove(written, { recursive: true, force: true })))))), Effect.when(fs.exists(written)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const runSwift = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists' }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index, replaced by each run' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths the target outputs name as {options.outputs.<n>}' }),
        dryRun: Schema.Boolean.annotate({ description: 'Prints invocations without running them, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({ description: 'Runs invocations in order without NX_ variables and with git status.branch off, stopping at the first failure' }),
    function* ({ runs, results = [], dryRun, __unparsed__: words }, { root: cwd }) {
        const fs = yield* FileSystem.FileSystem;
        const stage = yield* fs.makeTempDirectoryScoped();
        const bundles = results.map((at, index) => ({ written: join(stage, `${index}.xcresult`), kept: resolve(cwd, at) }));
        const preview = () => Effect.forEach(runs, (argv, index) => Console.log(`would run: ${CommandLine.display([...argv, ...words, ...(bundles[index] === undefined ? [] : ['-resultBundlePath', bundles[index].kept])])}`), { discard: true });
        const execute = () =>
            Effect.forEach(bundles, ({ kept }) => fs.remove(kept, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true }).pipe(
                Effect.andThen(
                    Effect.forEach(runs, (argv, index) => runCommand([...argv, ...words, ...(bundles[index] === undefined ? [] : ['-resultBundlePath', bundles[index].written])], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true }).pipe(
                        Effect.ensuring(Effect.orDie(Effect.forEach(bundles, ({ written, kept }) => moveBundle(fs, written, kept), { discard: true }))),
                    ),
                ),
            );
        yield* dryRun ? preview() : execute();
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSwift };
