import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-error-alias-in-failure', {
    valid: [
        { name: 'allows native Error passed to Effect.die, inline in Effect.fail, or wrapped as a cause', code: `import { Effect } from 'effect'; const err = new Error('bad'); Effect.die(err); Effect.fail(new Error('native rule')); Effect.fail(MyError.make({ cause: err }));` },
        { name: 'allows a local Error binding shadowed by a parameter', code: `import { Effect } from 'effect'; function run(Error) { const e = new Error(); return Effect.fail(e); }` },
    ],
    invalid: [
        { name: 'reports a native Error stored in a local variable passed to Effect.fail', code: `import { Effect as Fx } from 'effect';\nconst reason = new Error('missing');\nFx.fail(reason);`, errors: [{ messageId: 'error', line: 3 }] },
        { name: 'reports an aliased globalThis.Error constructor instantiated inside Effect.fail', code: `import { Effect as Fx } from 'effect';\nconst build = globalThis.Error;\nFx.fail(new build(message));`, errors: [{ messageId: 'error', line: 3 }] },
    ],
});
