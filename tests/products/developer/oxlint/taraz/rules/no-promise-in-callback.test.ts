import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-promise-in-callback', {
    valid: [
        { name: 'allows event listeners calling resume inside Effect.callback', code: `import { Effect } from 'effect'; Effect.callback((resume) => { host.once('x', () => resume(Effect.void)); });` },
        {
            name: 'allows promise handlers that pass resume to a helper or shadow resume locally',
            code: `import { Effect } from 'effect'; Effect.callback((resume) => { void pending.then(() => keep(resume)); }); Effect.callback((resume) => { void Promise.resolve(1).then(() => { const resume = keep; return resume(2); }); });`,
        },
    ],
    invalid: [
        { name: 'reports settling resume inside a promise .then callback', code: `import { Effect } from 'effect';\nEffect.callback((resume) => {\nrun().then((n) => resume(Effect.succeed(n))); });`, errors: [{ messageId: 'settled', line: 3 }] },
        { name: 'reports passing resume directly to promise .then', code: `import { Effect } from 'effect';\nconst pending = Promise.resolve(Effect.succeed(1));\nEffect.callback<number>((resume) => { void pending.then(resume); });`, errors: [{ messageId: 'settled', line: 3 }] },
        {
            name: 'reports settling an aliased resume binding inside promise .then',
            code: `import { Effect } from 'effect';\nconst pending = Promise.resolve(Effect.succeed(1));\nEffect.callback<number>((resume) => { const finish = resume; void pending.then((effect) => finish(effect)); });`,
            errors: [{ messageId: 'settled', line: 3 }],
        },
    ],
});
