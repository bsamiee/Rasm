import { mkdirSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { basename, dirname, isAbsolute, resolve } from 'node:path';
import { cwd, env } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Config, Effect, Function, Match, Option, Predicate, Record } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIPPED_VARIABLES = new Set(['LERNA_PACKAGE_NAME', 'CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT']);
const SHARED_HOST_VARIABLES = ['NX_TASK_TARGET_PROJECT', 'CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT'] as const;
const CAS_PREFIX = 'COMPILATION_CACHE_CAS_PATH=';
const XCODE_JOB_ACTIONS = new Set(['build', 'build-for-testing', 'analyze', 'archive', 'test']);
const SWIFT_JOB_ACTIONS = new Set(['build', 'test']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const sanitizedEnv = Effect.fnUntraced(function* (overrides?: ChildProcess.CommandOptions['env']) {
    const count = yield* Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0);
    const cleared = Record.map(
        Record.filter(env, (_, name) => name.startsWith('NX_') || STRIPPED_VARIABLES.has(name)),
        Function.constUndefined,
    );
    return { ...cleared, GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false', ...overrides };
});

const jobLimit = () => {
    const cores = availableParallelism();
    const shared = SHARED_HOST_VARIABLES.some((name) => Boolean(env[name]));
    return String(Math.max(2, shared ? Math.floor(cores / 2) : cores - 2));
};

const flagTarget = (argv: readonly CommandLine.Word[], base: string, ...flags: readonly string[]) =>
    flags.reduce<Option.Option<string>>(
        (found, flag) =>
            Option.orElse(found, () =>
                Option.liftPredicate(argv.indexOf(flag), (index) => index !== -1).pipe(
                    Option.flatMap((index) => Option.fromUndefinedOr(argv[index + 1])),
                    Option.filter((target): target is string => Predicate.isString(target) && target.length > 0),
                    Option.map((target) => `${resolve(base, target, flag === '-xctestrun' ? '../../..' : '.')}.lock`),
                ),
            ),
        Option.none(),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const runSanitized = Object.assign(
    Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) {
        const base = options?.cwd ?? cwd();
        const [program, action, ...rest] =
            basename(argv[0]) === 'xcodebuild'
                ? ([
                      argv[0],
                      ...argv.slice(1).map((word): CommandLine.Word => {
                          const value = Predicate.isString(word) && word.startsWith(CAS_PREFIX) ? word.slice(CAS_PREFIX.length) : '';
                          return value.length > 0 && !isAbsolute(value) ? `${CAS_PREFIX}${resolve(base, value)}` : word;
                      }),
                  ] as const)
                : argv;
        const normalized: readonly [program: string, ...args: readonly CommandLine.Word[]] = action === undefined ? [program] : [program, action, ...rest];
        const isHelp = rest.some((word) => word === '--help' || word === '-h' || word === '-help');
        const resolved: readonly [program: string, ...args: readonly CommandLine.Word[]] =
            Predicate.isString(action) && !isHelp
                ? Match.value(basename(program)).pipe(
                      Match.when('xcodebuild', () => (XCODE_JOB_ACTIONS.has(action) && !rest.some((word) => word === '-jobs') ? ([program, action, '-jobs', jobLimit(), ...rest] as const) : normalized)),
                      Match.when('swift', () => (SWIFT_JOB_ACTIONS.has(action) && !rest.some((word) => word === '--jobs' || word === '-j' || (Predicate.isString(word) && word.startsWith('--jobs='))) ? ([program, action, '--jobs', jobLimit(), ...rest] as const) : normalized)),
                      Match.orElse(() => normalized),
                  )
                : normalized;
        const lockFile = Match.value(basename(resolved[0])).pipe(
            Match.when('swift', () => flagTarget(resolved, base, '--scratch-path')),
            Match.when('xcodebuild', () => flagTarget(resolved, base, '-derivedDataPath', '-clonedSourcePackagesDirPath', '-xctestrun')),
            Match.orElse(Option.none<string>),
        );
        const command = yield* Option.match(lockFile, {
            onNone: () => Effect.succeed(resolved),
            onSome: (file) =>
                Effect.sync(() => {
                    mkdirSync(dirname(file), { recursive: true });
                    return ['/usr/bin/lockf', '-k', file, ...resolved] as const;
                }),
        });
        return yield* run(command, { ...options, env: yield* sanitizedEnv(options?.env) });
    }),
    { env: sanitizedEnv },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runSanitized };
