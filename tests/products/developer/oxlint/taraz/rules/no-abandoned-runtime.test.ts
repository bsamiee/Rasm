import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-abandoned-runtime', {
    valid: [
        {
            name: 'allows binding ManagedRuntime.make with disposal or owning it via Effect.acquireRelease',
            code: `import { Effect, ManagedRuntime } from 'effect'; const held = ManagedRuntime.make(layer); register(() => held.runPromise(task), held.dispose); Effect.acquireRelease(Effect.sync(() => ManagedRuntime.make(layer)), (r) => r.disposeEffect);`,
        },
    ],
    invalid: [
        {
            name: 'reports calling context() or reading contextEffect directly on ManagedRuntime.make',
            code: `import { ManagedRuntime } from 'effect';\nManagedRuntime.make(layer).context();\nconst services = ManagedRuntime.make(layer).contextEffect;`,
            errors: [
                { messageId: 'abandoned', line: 2 },
                { messageId: 'abandoned', line: 3 },
            ],
        },
        { name: 'reports invoking runPromise directly on an aliased ManagedRuntime.make', code: `import { ManagedRuntime as Runtime } from 'effect';\nRuntime.make(services).runPromise(task);`, errors: [{ messageId: 'abandoned', line: 2 }] },
    ],
});
