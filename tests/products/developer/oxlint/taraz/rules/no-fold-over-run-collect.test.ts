import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-fold-over-run-collect', {
    valid: [
        {
            name: 'allows mapping every collected row, converting to Buffer, or shadowed Array.from',
            code: `import { Buffer } from 'node:buffer'; import { Effect, Stream } from 'effect'; Effect.map(Stream.runCollect(s), (rows) => rows.map(read)); function* toBuf() { return Buffer.from(yield* Stream.runCollect(s)); } function* shadowed(Array) { return Array.from(yield* Stream.runCollect(s)); }`,
        },
        {
            name: 'allows collecting streams bounded by take, finite Schedule.recurs, Queue, once listener, or Stream.timeout',
            code: `import { Schedule, Stream } from 'effect'; Stream.tick(0).pipe(Stream.take(10), Stream.runCollect); Stream.make(1).pipe(Stream.repeat(Schedule.recurs(3)), Stream.runCollect); Stream.fromQueue(queue).pipe(Stream.runCollect); Stream.fromEventListener(target, 'change', { once: true }).pipe(Stream.runCollect); Stream.runCollect(Stream.timeout(Stream.tick(1000), 50));`,
        },
        {
            name: 'allows collecting shadowed stream bindings or listeners whose options object escaped mutation',
            code: `import { Stream } from 'effect'; const ticks = Stream.tick(10); function f(ticks) { return Stream.runCollect(ticks); } const options = { once: false }; start(options); Stream.fromEventListener(target, 'change', options).pipe(Stream.runCollect);`,
        },
        {
            name: 'allows collecting an unbounded stream bounded externally by finite Effect.timeout, Effect.race, or Effect.raceFirst',
            code: `import { Effect, Stream } from 'effect'; Stream.tick(0).pipe(Stream.runCollect, Effect.timeout(10)); const short = Effect.timeout(10); short(Stream.runCollect(Stream.tick(0))); Effect.race(Effect.succeed([]), Stream.runCollect(Stream.tick(10))); Stream.tick(0).pipe(Stream.runCollect, Effect.raceFirst(Effect.fail('closed')));`,
        },
    ],
    invalid: [
        { name: 'fixes Effect.map reading length over Stream.runCollect to Stream.runCount', code: `import { Effect, Stream } from 'effect';\nEffect.map(Stream.runCollect(s), (rows) => rows.length);`, output: `import { Stream } from 'effect';\nStream.runCount(s);`, errors: [{ messageId: 'folded', line: 2 }] },
        { name: 'reports folding Stream.runCollect with Array.join without autofixing', code: `import { Array, Effect, Stream } from 'effect';\ns.pipe(Stream.runCollect, Effect.map(Array.join('')));`, errors: [{ messageId: 'folded', line: 2 }] },
        {
            name: 'fixes redundant spread copy of yielded Stream.runCollect',
            code: `import { Stream } from 'effect';\nfunction* f() { return [...(yield* Stream.runCollect(s))]; }`,
            output: `import { Stream } from 'effect';\nfunction* f() { return yield* Stream.runCollect(s); }`,
            errors: [{ messageId: 'copied', line: 2 }],
        },
        {
            name: 'fixes redundant Array.from copy of piped Stream.runCollect',
            code: `import { Stream as S } from 'effect';\nfunction* f() { return Array.from(yield* rows.pipe(S.runCollect)); }`,
            output: `import { Stream as S } from 'effect';\nfunction* f() { return yield* rows.pipe(S.runCollect); }`,
            errors: [{ messageId: 'copied', line: 2 }],
        },
        {
            name: 'reports collecting streams driven by perpetual schedules or Stream.forever',
            code: `import { Schedule, Stream } from 'effect';\nconst continuous = Schedule.forever;\nStream.fromSchedule(Schedule.spaced('1 second')).pipe(Stream.runCollect);\nStream.make(1).pipe(Stream.repeat(Schedule.fixed(100)), Stream.runCollect);\nStream.succeed(1).pipe(Stream.map(read), Stream.forever, Stream.runCollect);\nStream.runCollect(Stream.fromSchedule(continuous));`,
            errors: [
                { messageId: 'unbounded', line: 3 },
                { messageId: 'unbounded', line: 4 },
                { messageId: 'unbounded', line: 5 },
                { messageId: 'unbounded', line: 6 },
            ],
        },
        {
            name: 'reports collecting tick, iterate, or event-listener streams with vacuous take or takeWhile bounds',
            code: `import { Stream as S, pipe } from 'effect';\nconst ticks = S.tick(10);\npipe(ticks, S.map(read), S.take(Infinity), S.runCollect);\nS.runCollect(S.take(S.iterate(1, next), Number.POSITIVE_INFINITY));\nS.fromEventListener(target, 'change').pipe(S.takeWhile(() => true), S.runCollect);`,
            errors: [
                { messageId: 'unbounded', line: 3 },
                { messageId: 'unbounded', line: 4 },
                { messageId: 'unbounded', line: 5 },
            ],
        },
        {
            name: 'reports collecting unbounded streams with non-terminating timeout, race, repeat, or uninterruptible wrappers',
            code: `import { Duration, Effect, Schedule, Stream } from 'effect';\nStream.fromSchedule(Schedule.forever).pipe(Stream.runCollect, Effect.timeout(Duration.infinity));\nEffect.race(Stream.runCollect(Stream.tick(0)), Effect.never);\nStream.runCollect(Stream.repeat(Stream.tick(10), Schedule.recurs(1)));\nStream.tick(10).pipe(Stream.runCollect, Effect.race(Effect.fail('closed')));\nEffect.timeout(Effect.uninterruptible(Stream.runCollect(Stream.never)), 50);\nStream.tick(10).pipe(Stream.runCollect, Effect.raceFirst(Effect.sleep(Infinity)));`,
            errors: [
                { messageId: 'unbounded', line: 2 },
                { messageId: 'unbounded', line: 3 },
                { messageId: 'unbounded', line: 4 },
                { messageId: 'unbounded', line: 5 },
                { messageId: 'unbounded', line: 6 },
                { messageId: 'unbounded', line: 7 },
            ],
        },
    ],
});
