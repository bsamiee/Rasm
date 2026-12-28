import { basename, dirname, join, resolve } from 'node:path';
import process, { platform } from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { NxRuntime } from '@rasm/nx/runtime';
import { runProcess } from '@rasm/process/run';
import { Array, Config, Effect, FileSystem, Function, Predicate, Record } from 'effect';
import { UserDirectories } from 'effect/persistence';
import type { CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const CALLER_SETTINGS = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT', ...(platform === 'darwin' ? ['SDKROOT'] : [])]);
const LOCKED_FLAGS = ['-derivedDataPath', '-clonedSourcePackagesDirPath', '-testProductsPath'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runDeveloperTool = Effect.fnUntraced(function* <E = never, R = never>([program, ...words]: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: Parameters<typeof runProcess<E, R>>[1]) {
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const clearedVariables = Record.map(
        Record.filter(process.env, (_, name) => name.startsWith('NX_') || CALLER_SETTINGS.has(name)),
        Function.constUndefined,
    );
    const env = { ...clearedVariables, GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false', ...options?.env };
    const run = (args: readonly CommandLine.Word[]) => runProcess([program, ...args], { ...options, env });
    const xcode = Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const args = words.includes('-derivedDataPath') && !words.includes('-clonedSourcePackagesDirPath') ? [...words, '-clonedSourcePackagesDirPath', join(yield* UserDirectories.make().cache('swift'), 'SourcePackages')] : words;
        const valuesOf = (flag: string) => args.flatMap((word, index) => (word === flag ? args.slice(index + 1, index + 2).filter(Predicate.isString) : [])).map((path) => resolve(options?.cwd ?? '.', path));
        const products = args.includes('build-for-testing') ? valuesOf('-testProductsPath').at(-1) : undefined;
        const locks = Array.dedupe(LOCKED_FLAGS.flatMap(valuesOf)).toSorted();
        yield* Effect.forEach(locks, (path) => fs.makeDirectory(dirname(path), { recursive: true }).pipe(Effect.andThen(NxRuntime.lock(`${path}.lock`))), { discard: true });
        const stagedProducts = products === undefined ? undefined : join(yield* fs.makeTempDirectoryScoped({ directory: dirname(products) }), basename(products));
        const result = yield* run(stagedProducts === undefined ? args : args.with(args.lastIndexOf('-testProductsPath') + 1, stagedProducts));
        yield* products !== undefined && stagedProducts !== undefined ? install([[stagedProducts, products]]) : Effect.void;
        return result;
    });
    const tool = basename(program);
    return yield* tool === 'xcodebuild' || (tool === 'xcrun' && words.includes('xcodebuild')) ? Effect.scoped(xcode) : run(words);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runDeveloperTool };
