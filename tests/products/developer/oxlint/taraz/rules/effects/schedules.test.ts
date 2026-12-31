import { Array, type Cron, Effect, Exit, Result, Schedule } from 'effect';
import { testRule } from '#/test-rule';

// --- [FIXTURES] ------------------------------------------------------------------------

const SCHEDULES: Readonly<Record<string, Schedule.Schedule<unknown, unknown, Cron.CronParseError>>> = {
    "Schedule.cron('* * * * *')": Schedule.cron('* * * * *'),
    "Schedule.duration('1 second')": Schedule.duration('1 second'),
    "Schedule.during('1 hour')": Schedule.during('1 hour'),
    'Schedule.exponential(100)': Schedule.exponential(100),
    'Schedule.fibonacci(100)': Schedule.fibonacci(100),
    'Schedule.fixed(100)': Schedule.fixed(100),
    'Schedule.forever': Schedule.forever,
    'Schedule.identity()': Schedule.identity<unknown>(),
    'Schedule.once': Schedule.once,
    'Schedule.recurs(3)': Schedule.recurs(3),
    'Schedule.recurs(Infinity)': Schedule.recurs(Infinity),
    'Schedule.spaced(100)': Schedule.spaced(100),
    'Schedule.windowed(100)': Schedule.windowed(100),
};

const STEPS: Readonly<Record<string, (schedule: Schedule.Schedule<unknown, unknown, Cron.CronParseError>) => Schedule.Schedule<unknown, unknown, Cron.CronParseError>>> = {
    'Schedule.addDelay(() => Effect.succeed(5))': Schedule.addDelay(() => Effect.succeed(5)),
    'Schedule.jittered': Schedule.jittered,
    'Schedule.map(() => 1)': Schedule.map(() => 1),
    'Schedule.modifyDelay(() => Effect.succeed(5))': Schedule.modifyDelay(() => Effect.succeed(5)),
    'Schedule.passthrough': Schedule.passthrough,
    'Schedule.setInputType()': Schedule.setInputType<unknown>(),
    'Schedule.tap(() => Effect.void)': Schedule.tap(() => Effect.void),
    'Schedule.upTo({ times: 5 })': Schedule.upTo({ times: 5 }),
};

const JOINS: Readonly<Record<string, (left: Schedule.Schedule<unknown, unknown, Cron.CronParseError>, right: Schedule.Schedule<unknown, unknown, Cron.CronParseError>) => Schedule.Schedule<unknown, unknown, Cron.CronParseError>>> = {
    'Schedule.concat($left, $right)': (left, right) => Schedule.concat(left, right),
    'Schedule.concatResult($left, $right)': (left, right) => Schedule.concatResult(left, right),
    'Schedule.max([$left, $right])': (left, right) => Schedule.max([left, right]),
    'Schedule.min([$left, $right])': (left, right) => Schedule.min([left, right]),
};

const schedules = Object.entries(SCHEDULES);

const [endless, ending] = Array.partition(
    await Effect.runPromise(
        Effect.forEach(
            [
                ...schedules,
                ...schedules.flatMap(([text, schedule]) => Object.entries(STEPS).map(([step, apply]) => [`${text}.pipe(${step})`, apply(schedule)] as const)),
                ...Object.entries(JOINS).flatMap(([join, apply]) => schedules.flatMap(([left, first]) => ['Schedule.forever', 'Schedule.recurs(3)'].flatMap((right) => Array.fromNullishOr(SCHEDULES[right]).map((second) => [join.replace('$left', left).replace('$right', right), apply(first, second)] as const)))),
            ],
            ([text, schedule]) =>
                Schedule.toStep(schedule).pipe(
                    Effect.flatMap((step) => Effect.forEach(Array.range(0, 100), (minute) => step(minute * 60_000, undefined))),
                    Effect.exit,
                    Effect.map((exit) => ({ text, ends: Exit.isFailure(exit) })),
                ),
        ),
    ),
    ({ text, ends }) => (ends ? Result.fail(text) : Result.succeed(text)),
);

const collectCase = (schedule: string) => ({ name: `collects a stream of ${schedule}`, code: `import { Effect, Schedule, Stream } from 'effect';\nStream.runCollect(Stream.fromSchedule(${schedule}));` });
const retryCase = (schedule: string) => ({ name: `retries on ${schedule}`, code: `import { Effect, Schedule } from 'effect';\nEffect.retryOrElse(work, ${schedule}, recover);` });

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-fold-over-run-collect', { valid: ending.map(collectCase), invalid: endless.map((schedule) => ({ ...collectCase(schedule), errors: [{ messageId: 'unbounded', line: 2 }] })) }, { everywhere: true });
testRule('no-ineffective-retry-limit', { valid: ending.map(retryCase), invalid: endless.map((schedule) => ({ ...retryCase(schedule), errors: [{ messageId: 'unreachable', line: 2 }] })) }, { everywhere: true });
