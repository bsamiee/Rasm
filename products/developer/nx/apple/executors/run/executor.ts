import { dirname, join, resolve } from 'node:path';
import { env } from 'node:process';
import { executor, spawn, UnparsedArguments } from '@rasm/nx/runtime';
import { Config, Effect, FileSystem, Function, Record, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations the plugin infers, each a program and its arguments' }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({
            description:
                "Result bundle paths, each removed before the first invocation runs, as xcodebuild refuses a result bundle path that exists, the invocation at a path's index writing its bundle through -resultBundlePath into a temporary folder that every bundle leaves for its path once the last invocation ends, as xcodebuild resolves the package graph again at each write under the root of a package it tests and invalidates the test bundles it runs",
        }),
        __unparsed__: UnparsedArguments,
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Files the configuration writes, which the target's outputs name through {options.outputs.<n>}" }),
    }).annotate({ title: 'Run', description: "Runs swift and xcodebuild invocations in order with Nx's per-task environment removed and git status.branch off after the caller's GIT_CONFIG_<n> entries, stopping at the first failure" }),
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
