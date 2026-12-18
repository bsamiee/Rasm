import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-immediately-closed-fork', {
    valid: [
        { name: 'accepts a fork whose fiber is joined', code: `import { Effect, Fiber } from 'effect'; Effect.scoped(Effect.flatMap(Effect.forkScoped(work), Fiber.join));` },
        { name: 'accepts a fork beside other work in its scope', code: `import { Effect } from 'effect'; Effect.scoped(Effect.gen(function* () { yield* Effect.forkScoped(background); yield* use(background); }));` },
        { name: 'accepts a fork that starts immediately', code: `import { Effect } from 'effect'; Effect.scoped(Effect.forkScoped(work, { startImmediately: true }));` },
        { name: 'accepts a fork that inherits its interruption', code: `import { Effect } from 'effect'; work.pipe(Effect.forkScoped({ uninterruptible: 'inherit' }), Effect.scoped);` },
        { name: 'accepts a fork whose options a spread can replace', code: `import { Effect } from 'effect'; work.pipe(Effect.forkScoped({ startImmediately: false, ...options }), Effect.scoped);` },
        { name: 'accepts a fork whose option is a getter', code: `import { Effect } from 'effect'; Effect.succeed(1).pipe(Effect.forkScoped({ get startImmediately() { return false; } }), Effect.scoped);` },
        { name: 'accepts a detached fork', code: `import { Effect } from 'effect'; Effect.scoped(Effect.forkDetach(work));` },
        { name: 'ignores a shadowed Effect', code: `import { Effect } from 'effect'; run((Effect) => Effect.scoped(Effect.forkScoped(work)));` },
        { name: 'ignores a curried fork that takes no effect', code: `import { Effect } from 'effect'; Effect.scoped(Effect.forkScoped({ startImmediately: false }));` },
        { name: 'ignores a pipe method of an unknown value', code: `import { Effect } from 'effect'; custom.pipe(Effect.forkScoped, Effect.scoped);` },
        { name: 'accepts a held fork another function reads', code: `import { Effect, Fiber } from 'effect'; const open = Effect.forkScoped(work); keep(open); Effect.scoped(Effect.flatMap(open, Fiber.join));` },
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

testRule('no-piped-uninterruptible-fork', {
    valid: [
        { name: 'accepts the uninterruptible option of a fork', code: `import { Effect } from 'effect'; Effect.forkChild(run, { uninterruptible: true });` },
        { name: 'accepts an uninterruptible effect that is mapped', code: `import { Effect } from 'effect'; Effect.uninterruptible(run).pipe(Effect.map(f));` },
        { name: 'accepts an uninterruptible effect run as a promise', code: `import { Effect } from 'effect'; Effect.runPromise(Effect.uninterruptible(run));` },
        { name: 'accepts an uninterruptible effect run as a fiber', code: `import { Effect } from 'effect'; Effect.runFork(Effect.uninterruptible(run));` },
        { name: 'accepts a fork that starts immediately', code: `import { Effect } from 'effect'; Effect.forkChild(Effect.uninterruptible(run), { startImmediately: true });` },
        { name: 'accepts a curried fork that starts immediately', code: `import { Effect } from 'effect'; Effect.forkIn(scope, { startImmediately: true })(Effect.uninterruptible(run));` },
        { name: 'accepts a fork with options held outside the module', code: `import { Effect } from 'effect'; run.pipe(Effect.uninterruptible, Effect.forkChild(options));` },
        { name: 'accepts a fork with held options that start immediately', code: `import { Effect } from 'effect'; const options = { startImmediately: true } as const; run.pipe(Effect.uninterruptible, Effect.forkChild(options));` },
    ],
    invalid: [
        {
            name: 'suggests passing uninterruptible option directly on Effect.forkChild',
            code: `import { Effect } from 'effect';\nEffect.forkChild(Effect.uninterruptible(run));`,
            errors: [{ messageId: 'late', line: 2, suggestions: [{ messageId: 'late', output: `import { Effect } from 'effect';\nEffect.forkChild(run, { uninterruptible: true });` }] }],
        },
        {
            name: 'suggests rewriting piped Effect.uninterruptible into Effect.forkDetach options',
            code: `import { Effect } from 'effect';\nrun.pipe(Effect.uninterruptible, Effect.forkDetach);`,
            errors: [{ messageId: 'late', line: 2, suggestions: [{ messageId: 'late', output: `import { Effect } from 'effect';\nEffect.forkDetach(run, { uninterruptible: true });` }] }],
        },
        {
            name: 'suggests rewriting piped Effect.uninterruptible into Effect.forkIn options',
            code: `import { Effect } from 'effect';\nrun.pipe(Effect.uninterruptible, Effect.forkIn(scope));`,
            errors: [{ messageId: 'late', line: 2, suggestions: [{ messageId: 'late', output: `import { Effect } from 'effect';\nEffect.forkIn(run, scope, { uninterruptible: true });` }] }],
        },
        { name: 'reports curried Effect.forkIn with explicit startImmediately false without suggesting a lossy rewrite', code: `import { Effect } from 'effect';\nEffect.forkIn(scope, { startImmediately: false })(Effect.uninterruptible(run));`, errors: [{ messageId: 'late', line: 2, suggestions: null }] },
    ],
});
