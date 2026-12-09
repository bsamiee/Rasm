import { env } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Config, Effect, Function, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runSanitized = Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) {
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const cleared = Record.map(
        Record.filter(env, (_, name) => name.startsWith('NX_') || name === 'LERNA_PACKAGE_NAME'),
        Function.constUndefined,
    );
    const { subject, stdout, stderr } = yield* run(argv, {
        ...options,
        env: { ...cleared, GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false', ...options?.env },
    });
    return { subject, stdout, stderr };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSanitized };
