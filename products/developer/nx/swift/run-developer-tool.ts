import { basename, dirname, join, resolve } from 'node:path';
import process, { platform } from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { NxRuntime } from '@rasm/nx/runtime';
import { runProcess } from '@rasm/process/run';
import { Array, Config, type Duration, Effect, FileSystem, Function, Predicate, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const CALLER_SETTINGS = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT', ...(platform === 'darwin' ? ['SDKROOT'] : [])]);
const LOCKED_FLAGS = ['-derivedDataPath', '-clonedSourcePackagesDirPath', '-testProductsPath'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const sanitizedEnv = Effect.fnUntraced(function* (overrides?: ChildProcess.CommandOptions['env']) {
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const clearedVariables = Record.map(
        Record.filter(process.env, (_, name) => name.startsWith('NX_') || CALLER_SETTINGS.has(name)),
        Function.constUndefined,
    );
    return { ...clearedVariables, GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false', ...overrides };
});

const runDeveloperTool = Object.assign(
    Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions & { readonly timeout?: Duration.Input | undefined }) {
        const fs = yield* FileSystem.FileSystem;
        const valuesOf = (flag: string) => argv.flatMap((word, index) => (word === flag ? argv.slice(index + 1, index + 2).filter(Predicate.isString) : [])).map((path) => resolve(options?.cwd ?? '.', path));
        const products = argv.includes('build-for-testing') ? valuesOf('-testProductsPath').at(-1) : undefined;
        const locks = Array.dedupe(LOCKED_FLAGS.flatMap(valuesOf)).toSorted();
        yield* Effect.forEach(locks, (path) => NxRuntime.lock(`${path}.lock`), { discard: true });
        const stagedProducts = products === undefined ? undefined : join(yield* fs.makeDirectory(dirname(products), { recursive: true }).pipe(Effect.andThen(fs.makeTempDirectoryScoped({ directory: dirname(products) }))), basename(products));
        const args = stagedProducts === undefined ? argv.slice(1) : argv.slice(1).with(argv.lastIndexOf('-testProductsPath'), stagedProducts);
        const result = yield* runProcess([argv[0], ...args], { ...options, env: yield* sanitizedEnv(options?.env) });
        yield* products !== undefined && stagedProducts !== undefined ? install([[stagedProducts, products]]) : Effect.void;
        return result;
    }, Effect.scoped),
    { env: sanitizedEnv },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runDeveloperTool };
