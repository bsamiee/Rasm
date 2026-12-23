import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-abandoned-runtime', {
    valid: [
        { name: 'accepts a held runtime whose owner disposes it', code: `import { ManagedRuntime } from 'effect'; const held = ManagedRuntime.make(layer); register(() => held.runPromise(task), held.dispose);` },
        { name: 'accepts a runtime acquired in a scope', code: `import { Effect, ManagedRuntime } from 'effect'; Effect.acquireRelease(Effect.sync(() => ManagedRuntime.make(layer)), (r) => r.disposeEffect);` },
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

testRule('no-run-outside-program', {
    valid: [
        { name: 'allows runMain as the final statement of a module with no exports', code: `import { NodeRuntime } from '@effect/platform-node'; NodeRuntime.runMain(program);` },
        { name: 'allows runMain guarded by top-level if (import.meta.main) even when the module exports values', code: `import { NodeRuntime } from '@effect/platform-node'; export const a = 1; if (import.meta.main) { NodeRuntime.runMain(a); }` },
        { name: 'accepts a runner that is inspected, not called', code: `import { NodeRuntime } from '@effect/platform-node'; export const describeRunner = () => typeof NodeRuntime.runMain;` },
        { name: 'accepts a renamed runner under import.meta.main', code: `import { NodeRuntime } from '@effect/platform-node'; const launch = NodeRuntime.runMain; if (import.meta.main) launch(program);` },
        { name: 'accepts a configured runner under import.meta.main', code: `import { NodeRuntime } from '@effect/platform-node'; const launch = NodeRuntime.runMain({ disableErrorReporting: true }); if (import.meta.main) launch(program);` },
    ],
    invalid: [
        { name: 'reports runMain inside an exported function', code: `import { NodeRuntime } from '@effect/platform-node';\nexport const start = () => NodeRuntime.runMain(program);`, errors: [{ messageId: 'outside', line: 2 }] },
        { name: 'reports top-level runMain in a module that also exports a binding', code: `import { NodeRuntime } from '@effect/platform-node';\nexport const a = 1;\nNodeRuntime.runMain(a);`, errors: [{ messageId: 'outside', line: 3 }] },
        { name: 'reports top-level runMain followed by another statement', code: `import { NodeRuntime } from '@effect/platform-node';\nNodeRuntime.runMain(program);\nstart();`, errors: [{ messageId: 'outside', line: 2 }] },
        { name: 'reports runMain scheduled inside a callback', code: `import { NodeRuntime } from '@effect/platform-node';\nqueueMicrotask(() => NodeRuntime.runMain(program));`, errors: [{ messageId: 'outside', line: 2 }] },
        { name: 'reports a renamed runner in an exported function', code: `import { NodeRuntime } from '@effect/platform-node';\nconst launch = NodeRuntime.runMain;\nexport const start = () => launch(program);`, errors: [{ messageId: 'outside', line: 3 }] },
        { name: 'reports a configured runner in an exported function', code: `import { NodeRuntime } from '@effect/platform-node';\nconst launch = NodeRuntime.runMain({ disableErrorReporting: true });\nexport const start = () => launch(program);`, errors: [{ messageId: 'outside', line: 3 }] },
    ],
});
