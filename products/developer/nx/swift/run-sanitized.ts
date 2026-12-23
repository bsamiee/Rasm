import { resolve } from 'node:path';
import process from 'node:process';
import { Runtime } from '@rasm/nx/runtime';
import { run } from '@rasm/process/child/run';
import { Config, Effect, FileSystem, Function, Predicate, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const CALLER_SETTINGS = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT']);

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
    Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) {
        const named = (flag: string) => argv.flatMap((word, index) => (word === flag ? argv.slice(index + 1, index + 2).filter(Predicate.isString) : [])).map((at) => resolve(options?.cwd ?? '.', at));
        const products = named('-testProductsPath');
        yield* Effect.forEach([...named('-derivedDataPath'), ...products], (at) => Runtime.hold(`${at}.lock`), { discard: true });
        yield* argv.includes('build-for-testing') ? Effect.forEach(products, (at) => FileSystem.FileSystem.use((fs) => fs.remove(at, { recursive: true, force: true })), { discard: true }) : Effect.void;
        return yield* run(argv, { ...options, env: yield* sanitizedEnv(options?.env) });
    }, Effect.scoped),
    { env: sanitizedEnv },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSanitized };
