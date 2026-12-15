import { availableParallelism } from 'node:os';
import { basename, dirname, resolve } from 'node:path';
import process, { cwd } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Function, Match, Option, Predicate, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIPPED_VARIABLES = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT']);
const XCODE_JOB_ACTIONS = new Set(['build', 'build-for-testing', 'analyze', 'archive', 'install', 'test']);
const SWIFT_JOB_ACTIONS = new Set(['build', 'test']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const sanitizedEnv = Effect.fnUntraced(function* (overrides?: ChildProcess.CommandOptions['env']) {
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const cleared = Record.map(
        Record.filter(process.env, (_, name) => name.startsWith('NX_') || STRIPPED_VARIABLES.has(name)),
        Function.constUndefined,
    );
    return { ...cleared, GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false', ...overrides };
});

const jobLimit = Config.option(Config.NonEmptyString('NX_TASK_TARGET_PROJECT')).pipe(
    Effect.map((insideTask) => {
        const cores = availableParallelism();
        return String(Math.max(2, Option.isSome(insideTask) ? Math.floor(cores / 2) : cores - 2));
    }),
);

const flagTargets = (argv: readonly CommandLine.Word[], base: string, ...flags: readonly string[]) =>
    flags.flatMap((flag) =>
        Option.liftPredicate(argv.indexOf(flag), (index) => index !== -1).pipe(
            Option.flatMap((index) => Option.fromUndefinedOr(argv[index + 1])),
            Option.filter((target): target is string => Predicate.isString(target) && target.length > 0),
            Option.map((target) => `${resolve(base, target, flag === '-xctestrun' ? '../../..' : '.')}.lock`),
            Option.toArray,
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const runSanitized = Object.assign(
    Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) {
        const fs = yield* FileSystem.FileSystem;
        const base = options?.cwd ?? cwd();
        const [program, action, ...rest] = argv;
        const isHelp = rest.some((word) => word === '--help' || word === '-h' || word === '-help');
        const jobs = yield* jobLimit;
        const resolved: readonly [program: string, ...args: readonly CommandLine.Word[]] =
            Predicate.isString(action) && !isHelp
                ? Match.value(basename(program)).pipe(
                      Match.when('xcodebuild', () => (argv.some((word) => Predicate.isString(word) && XCODE_JOB_ACTIONS.has(word)) && !rest.some((word) => word === '-jobs') ? ([program, action, '-jobs', jobs, ...rest] as const) : argv)),
                      Match.when('swift', () => (SWIFT_JOB_ACTIONS.has(action) && !rest.some((word) => word === '--jobs' || word === '-j' || (Predicate.isString(word) && word.startsWith('--jobs='))) ? ([program, action, '--jobs', jobs, ...rest] as const) : argv)),
                      Match.orElse(() => argv),
                  )
                : argv;
        const lockFiles = Match.value(basename(resolved[0])).pipe(
            Match.when('swift', () => flagTargets(resolved, base, '--scratch-path')),
            Match.when('xcodebuild', () => flagTargets(resolved, base, '-clonedSourcePackagesDirPath', '-derivedDataPath', '-xctestrun')),
            Match.orElse(() => []),
        );
        yield* Effect.forEach(lockFiles, (file) => fs.makeDirectory(dirname(file), { recursive: true }), { discard: true });
        const command = Array.matchLeft(lockFiles, { onEmpty: () => resolved, onNonEmpty: (outer, inner) => ['/usr/bin/lockf', '-k', outer, ...inner.flatMap((file) => ['/usr/bin/lockf', '-k', file]), ...resolved] as const });
        return yield* run(command, { ...options, env: yield* sanitizedEnv(options?.env) });
    }),
    { env: sanitizedEnv },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSanitized };
