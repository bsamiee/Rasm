import process from 'node:process';
import { run } from '@rasm/process/child/run';
import { Config, Effect, Function, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const runSanitized = Object.assign((argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) => Effect.flatMap(sanitizedEnv(options?.env), (env) => run(argv, { ...options, env })), { env: sanitizedEnv });

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSanitized };
