import { basename, dirname, resolve } from 'node:path';
import process, { cwd } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Function, Option, Predicate, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIPPED_VARIABLES = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const sanitizedEnv = Effect.fnUntraced(function* (overrides?: ChildProcess.CommandOptions['env']) {
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const cleared = Record.map(
        Record.filter(process.env, (_, name) => name.startsWith('NX_') || STRIPPED_VARIABLES.has(name)),
        Function.constUndefined,
    );
    return { ...cleared, GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false', ...overrides };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runSanitized = Object.assign(
    Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) {
        const fs = yield* FileSystem.FileSystem;
        const base = options?.cwd ?? cwd();
        const lockFiles = (basename(argv[0]) === 'xcodebuild' ? ['-clonedSourcePackagesDirPath', '-derivedDataPath', '-xctestrun'] : []).flatMap((flag) =>
            Option.liftPredicate(argv.indexOf(flag), (index) => index !== -1).pipe(
                Option.flatMap((index) => Option.fromUndefinedOr(argv[index + 1])),
                Option.filter((target): target is string => Predicate.isString(target) && target.length > 0),
                Option.map((target) => `${resolve(base, target, flag === '-xctestrun' ? '../../..' : '.')}.lock`),
                Option.toArray,
            ),
        );
        yield* Effect.forEach(lockFiles, (file) => fs.makeDirectory(dirname(file), { recursive: true }), { discard: true });
        const command = Array.matchLeft(lockFiles, { onEmpty: () => argv, onNonEmpty: (outer, inner) => ['/usr/bin/lockf', '-k', outer, ...inner.flatMap((file) => ['/usr/bin/lockf', '-k', file]), ...argv] as const });
        return yield* run(command, { ...options, env: yield* sanitizedEnv(options?.env) });
    }),
    { env: sanitizedEnv },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSanitized };
