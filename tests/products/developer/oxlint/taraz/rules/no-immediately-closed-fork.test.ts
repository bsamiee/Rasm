import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-immediately-closed-fork', {
    valid: [
        { name: 'allows scoped fork whose fiber is joined or used before scope closes', code: `import { Effect, Fiber } from 'effect'; Effect.scoped(Effect.flatMap(Effect.forkScoped(work), Fiber.join)); Effect.scoped(Effect.gen(function* () { yield* Effect.forkScoped(background); yield* use(background); }));` },
        {
            name: 'allows scoped fork with startImmediately, uninterruptible, or spread options',
            code: `import { Effect } from 'effect'; Effect.scoped(Effect.forkScoped(work, { startImmediately: true })); work.pipe(Effect.forkScoped({ uninterruptible: 'inherit' }), Effect.scoped); work.pipe(Effect.forkScoped({ startImmediately: false, ...options }), Effect.scoped);`,
        },
        {
            name: 'allows forkDetach, shadowed Effect, unapplied curried forkScoped, and non-Effect pipe receivers',
            code: `import { Effect } from 'effect'; Effect.scoped(Effect.forkDetach(work)); run((Effect) => Effect.scoped(Effect.forkScoped(work))); Effect.scoped(Effect.forkScoped({ startImmediately: false })); custom.pipe(Effect.forkScoped, Effect.scoped);`,
        },
        {
            name: 'allows forkScoped with getter options or when the forked effect is also read elsewhere',
            code: `import { Effect, Fiber } from 'effect'; Effect.succeed(1).pipe(Effect.forkScoped({ get startImmediately() { return false; } }), Effect.scoped); const open = Effect.forkScoped(work); keep(open); Effect.scoped(Effect.flatMap(open, Fiber.join));`,
        },
    ],
    invalid: [
        { name: 'reports direct Effect.scoped wrapping Effect.forkScoped', code: `import { Effect } from 'effect';\nEffect.scoped(Effect.forkScoped(work));`, errors: [{ messageId: 'closed', line: 2 }] },
        { name: 'reports piped forkScoped with uninterruptible false immediately closed by Effect.scoped', code: `import { Effect, pipe } from 'effect';\npipe(work, Effect.forkScoped({ uninterruptible: false }), Effect.scoped);`, errors: [{ messageId: 'closed', line: 2 }] },
        { name: 'reports method-piped forkScoped and scoped from effect/Effect', code: `import { forkScoped, scoped, sync } from 'effect/Effect';\nsync(run).pipe(forkScoped, scoped);`, errors: [{ messageId: 'closed', line: 2 }] },
        { name: 'reports curried forkScoped with startImmediately false wrapped in scoped', code: `import * as FX from 'effect/Effect';\nFX.scoped(FX.forkScoped({ startImmediately: false })(work));`, errors: [{ messageId: 'closed', line: 2 }] },
        {
            name: 'reports scoped fork bridged only by Effect.asVoid or Effect.as',
            code: `import { Effect, Stream } from 'effect';\nEffect.scoped(Effect.asVoid(Effect.forkScoped(work, undefined)));\nconst options = { startImmediately: false } as const;\nStream.runDrain(events).pipe(Effect.forkScoped(options), Effect.as([]), Effect.scoped);`,
            errors: [
                { messageId: 'closed', line: 2 },
                { messageId: 'closed', line: 4 },
            ],
        },
        { name: 'reports single-read local variable holding forkScoped immediately closed via Effect.as and Effect.scoped', code: `import { Effect } from 'effect';\nconst opened = Effect.forkScoped(work);\nEffect.scoped(Effect.as(opened, 0));`, errors: [{ messageId: 'closed', line: 2 }] },
    ],
});
