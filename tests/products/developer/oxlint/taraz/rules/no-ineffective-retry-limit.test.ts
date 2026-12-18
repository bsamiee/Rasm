import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-ineffective-retry-limit', {
    valid: [
        { name: 'allows explicitly indefinite Schedule.forever in Effect.retry', code: `import { Effect, Schedule } from 'effect'; Effect.retry(work, Schedule.forever);` },
        {
            name: 'allows finite times caps and Schedule.upTo with a finite times cap alongside infinite duration',
            code: `import { Duration, Effect, Schedule } from 'effect'; Effect.retry(work, { schedule: Schedule.spaced(100), times: 3 }); work.pipe(Effect.retry(Schedule.spaced(10).pipe(Schedule.upTo({ duration: Duration.infinity, times: 5 }))));`,
        },
        { name: 'allows Schedule.max when at least one branch is finite', code: `import { Effect, Schedule } from 'effect'; Effect.retryOrElse(work, Schedule.max([Schedule.forever, Schedule.recurs(3)]), rescue); Effect.retry(work, Schedule.max([Schedule.recurs(Infinity), Schedule.recurs(2)]));` },
        { name: 'allows options with an unknown imported schedule, spread options, or until predicate', code: `import { Effect } from 'effect'; Effect.retry(work, { times: Infinity, schedule: imported }); Effect.retry(work, { times: Infinity, ...options }); Effect.retry(work, { times: Infinity, until: enough });` },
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
