import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-piped-uninterruptible-fork', {
    valid: [
        { name: 'allows passing uninterruptible option directly to forkChild or piping non-fork steps', code: `import { Effect } from 'effect'; Effect.forkChild(run, { uninterruptible: true }); Effect.uninterruptible(run).pipe(Effect.map(f));` },
        { name: 'allows running uninterruptible effects with runPromise or runFork', code: `import { Effect } from 'effect'; Effect.runPromise(Effect.uninterruptible(run)); Effect.runFork(Effect.uninterruptible(run));` },
        {
            name: 'allows forking uninterruptible effects when startImmediately is true or options are dynamic',
            code: `import { Effect } from 'effect'; Effect.forkChild(Effect.uninterruptible(run), { startImmediately: true }); Effect.forkIn(scope, { startImmediately: true })(Effect.uninterruptible(run)); run.pipe(Effect.uninterruptible, Effect.forkChild(options)); const fixed = { startImmediately: true } as const; run.pipe(Effect.uninterruptible, Effect.forkChild(fixed));`,
        },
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
