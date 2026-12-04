import { dirname, join, resolve } from 'node:path';
import { env } from 'node:process';
import { executor, spawn } from '@rasm/nx/runtime';
import { Config, Effect, FileSystem, Function, Record, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists' }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index, replaced by each run' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths the target outputs name as {options.outputs.<n>}' }),
    }).annotate({ description: 'Runs swift and xcodebuild invocations in order without NX_ variables and with git status.branch off, stopping at the first failure' }),
    function* ({ runs, results = [], __unparsed__: words }, { root: cwd }) {
        const [fs, count] = yield* Effect.all([FileSystem.FileSystem, Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0)]);
        const stage = yield* fs.makeTempDirectoryScoped();
        const bundles = results.map((at, index) => ({ written: join(stage, `${index}.xcresult`), kept: resolve(cwd, at) }));
        const tasked = Record.filter(env, (_, name) => name.startsWith('NX_') || name === 'LERNA_PACKAGE_NAME');
        const cleared = { ...Record.map(tasked, Function.constUndefined), GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false' };
        yield* Effect.forEach(bundles, ({ kept }) => fs.remove(kept, { recursive: true, force: true }), { discard: true });
        yield* Effect.forEach(runs, (argv, index) => spawn([...argv, ...words, ...(bundles[index] === undefined ? [] : ['-resultBundlePath', bundles[index].written])], { cwd, env: cleared, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true }).pipe(
            Effect.ensuring(Effect.orDie(Effect.forEach(bundles, ({ written, kept }) => Effect.when(Effect.andThen(fs.makeDirectory(dirname(kept), { recursive: true }), fs.rename(written, kept)), fs.exists(written)), { discard: true }))),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
