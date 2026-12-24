import { basename, dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { Runtime } from '@rasm/nx/runtime';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Function, Predicate, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const CALLER_SETTINGS = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT']);
const LOCKED_FLAGS = ['-derivedDataPath', '-clonedSourcePackagesDirPath', '-testProductsPath'] as const;
const XCODE_BUILD_ACTIONS = new Set(['build', 'analyze', 'archive', 'install', 'build-for-testing']);
const WHITESPACE = /\s/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const sanitizedEnv = Effect.fnUntraced(function* (overrides?: ChildProcess.CommandOptions['env']) {
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const cleared = Record.map(
        Record.filter(process.env, (_, name) => name.startsWith('NX_') || CALLER_SETTINGS.has(name)),
        Function.constUndefined,
    );
    return { ...cleared, GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false', ...overrides };
});

const runSanitized = Object.assign(
    Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: Parameters<typeof run>[1]) {
        const fs = yield* FileSystem.FileSystem;
        const named = (flag: string) => argv.flatMap((word, index) => (word === flag ? argv.slice(index + 1, index + 2).filter(Predicate.isString) : [])).map((at) => resolve(options?.cwd ?? '.', at));
        const products = argv.includes('build-for-testing') ? named('-testProductsPath').at(-1) : undefined;
        const locks = Array.dedupe(LOCKED_FLAGS.flatMap(named)).toSorted();
        yield* Effect.forEach(locks, (at) => Runtime.hold(`${at}.lock`), { discard: true });
        const staged = products === undefined ? undefined : join(yield* fs.makeDirectory(dirname(products), { recursive: true }).pipe(Effect.andThen(fs.makeTempDirectoryScoped({ directory: dirname(products) }))), basename(products));
        const destination = argv.lastIndexOf('-testProductsPath');
        const prefixMapping =
            options?.cwd !== undefined && basename(argv[0]) === 'xcodebuild' && argv.some((word) => Predicate.isString(word) && XCODE_BUILD_ACTIONS.has(word)) && !argv.some((word) => Predicate.isString(word) && word.startsWith('SWIFT_OTHER_PREFIX_MAPPINGS='))
                ? yield* fs.realPath(options.cwd).pipe(
                      Effect.orElseSucceed(() => resolve(options.cwd ?? '.')),
                      Effect.map((realRoot) => (WHITESPACE.test(realRoot) ? Array.empty<string>() : [`SWIFT_OTHER_PREFIX_MAPPINGS=${realRoot}=/^checkout`])),
                  )
                : Array.empty<string>();
        const args = staged === undefined ? argv.slice(1) : argv.slice(1).with(destination, staged);
        const result = yield* run([argv[0], ...args, ...prefixMapping], { ...options, env: yield* sanitizedEnv(options?.env) });
        yield* products !== undefined && staged !== undefined ? install([[staged, products]]) : Effect.void;
        return result;
    }, Effect.scoped),
    { env: sanitizedEnv },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSanitized };
