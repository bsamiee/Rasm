import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-error-alias-in-failure', {
    valid: [
        { name: 'accepts a held native error that dies', code: `import { Effect } from 'effect'; const err = new Error('bad'); Effect.die(err);` },
        { name: 'leaves an inline native error to the native rule', code: `import { Effect } from 'effect'; Effect.fail(new Error('native rule'));` },
        { name: 'accepts a held native error kept as a cause', code: `import { Effect } from 'effect'; const err = new Error('bad'); Effect.fail(MyError.make({ cause: err }));` },
        { name: 'accepts a held error of another class', code: `import { Effect } from 'effect'; const reason = new AppError('missing'); Effect.fail(reason);` },
        { name: 'allows a local Error binding shadowed by a parameter', code: `import { Effect } from 'effect'; function run(Error) { const e = new Error(); return Effect.fail(e); }` },
    ],
    invalid: [
        { name: 'reports a native Error stored in a local variable passed to Effect.fail', code: `import { Effect as Fx } from 'effect';\nconst reason = new Error('missing');\nFx.fail(reason);`, errors: [{ messageId: 'error', line: 3 }] },
        { name: 'reports an aliased globalThis.Error constructor instantiated inside Effect.fail', code: `import { Effect as Fx } from 'effect';\nconst build = globalThis.Error;\nFx.fail(new build(message));`, errors: [{ messageId: 'error', line: 3 }] },
    ],
});

testRule('no-ineffective-retry-limit', {
    valid: [
        { name: 'allows explicitly indefinite Schedule.forever in Effect.retry', code: `import { Effect, Schedule } from 'effect'; Effect.retry(work, Schedule.forever);` },
        { name: 'accepts a finite count beside an endless schedule', code: `import { Effect, Schedule } from 'effect'; Effect.retry(work, { schedule: Schedule.spaced(100), times: 3 });` },
        { name: 'accepts a finite count beside an infinite duration', code: `import { Duration, Effect, Schedule } from 'effect'; work.pipe(Effect.retry(Schedule.spaced(10).pipe(Schedule.upTo({ duration: Duration.infinity, times: 5 }))));` },
        { name: 'accepts a fallback after the shortest of two schedules', code: `import { Effect, Schedule } from 'effect'; Effect.retryOrElse(work, Schedule.max([Schedule.forever, Schedule.recurs(3)]), rescue);` },
        { name: 'accepts an infinite count bounded by a finite branch', code: `import { Effect, Schedule } from 'effect'; Effect.retry(work, Schedule.max([Schedule.recurs(Infinity), Schedule.recurs(2)]));` },
        { name: 'accepts an infinite count beside an imported schedule', code: `import { Effect } from 'effect'; Effect.retry(work, { times: Infinity, schedule: imported });` },
        { name: 'accepts an infinite count a later spread can replace', code: `import { Effect } from 'effect'; Effect.retry(work, { times: Infinity, ...options });` },
        { name: 'accepts an infinite count beside a predicate', code: `import { Effect } from 'effect'; Effect.retry(work, { times: Infinity, until: enough });` },
        { name: 'allows shadowed Infinity binding in times option', code: `import { Effect } from 'effect'; function f(Infinity: number) { return Effect.retry(work, { times: Infinity }); }` },
    ],
    invalid: [
        { name: 'reports Schedule.upTo with Duration.infinity on a spaced schedule', code: `import { Duration, Effect, Schedule } from 'effect';\nconst limit = Schedule.spaced(10).pipe(Schedule.upTo({ duration: Duration.infinity }));\nwork.pipe(Effect.retry(limit));`, errors: [{ messageId: 'ineffective', line: 3 }] },
        { name: 'reports Schedule.recurs with Number.POSITIVE_INFINITY in Stream.retry', code: `import { Schedule, Stream } from 'effect';\nStream.retry(source, Schedule.recurs(Number.POSITIVE_INFINITY));`, errors: [{ messageId: 'ineffective', line: 2 }] },
        { name: 'reports Effect.retry with times set to Infinity', code: `import { Effect } from 'effect';\nEffect.retry(work, { times: Infinity });`, errors: [{ messageId: 'ineffective', line: 2 }] },
        {
            name: 'reports Schedule.upTo with empty options or string Infinity duration',
            code: `import { Effect, Schedule, pipe } from 'effect';\nEffect.retry(work, pipe(Schedule.forever, Schedule.upTo({})));\nEffect.retry(work, Schedule.upTo(Schedule.forever, { duration: 'Infinity' }));`,
            errors: [
                { messageId: 'ineffective', line: 2 },
                { messageId: 'ineffective', line: 3 },
            ],
        },
        {
            name: 'reports Schedule.min and Schedule.concat containing an infinite recurs branch',
            code: `import { Effect, Schedule } from 'effect';\nconst attempts = [Schedule.recurs(Infinity), Schedule.once] as const;\nEffect.retry(work, Schedule.min(attempts));\nEffect.retry(work, Schedule.concat(Schedule.once, Schedule.recurs(Infinity)));`,
            errors: [
                { messageId: 'ineffective', line: 3 },
                { messageId: 'ineffective', line: 4 },
            ],
        },
        { name: 'reports unreachable fallback in Effect.retryOrElse when Schedule.min includes Schedule.forever', code: `import { Effect, Schedule } from 'effect';\nEffect.retryOrElse(work, Schedule.min([Schedule.recurs(1), Schedule.forever]), recover);`, errors: [{ messageId: 'unreachable', line: 2 }] },
    ],
});
