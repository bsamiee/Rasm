import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-run-outside-program', {
    valid: [
        { name: 'allows runMain as the final statement of a module with no exports', code: `import { NodeRuntime } from '@effect/platform-node'; NodeRuntime.runMain(program);` },
        { name: 'allows runMain guarded by top-level if (import.meta.main) even when the module exports values', code: `import { NodeRuntime } from '@effect/platform-node'; export const a = 1; if (import.meta.main) { NodeRuntime.runMain(a); }` },
        {
            name: 'allows aliased or configured runMain invoked under if (import.meta.main) and non-call typeof inspection',
            code: `import { NodeRuntime } from '@effect/platform-node'; export const describeRunner = () => typeof NodeRuntime.runMain; const launch = NodeRuntime.runMain({ disableErrorReporting: true }); if (import.meta.main) launch(program);`,
        },
    ],
    invalid: [
        { name: 'reports runMain inside an exported function', code: `import { NodeRuntime } from '@effect/platform-node';\nexport const start = () => NodeRuntime.runMain(program);`, errors: [{ messageId: 'outside', line: 2 }] },
        { name: 'reports top-level runMain in a module that also exports a binding', code: `import { NodeRuntime } from '@effect/platform-node';\nexport const a = 1;\nNodeRuntime.runMain(a);`, errors: [{ messageId: 'outside', line: 3 }] },
        { name: 'reports top-level runMain followed by another statement', code: `import { NodeRuntime } from '@effect/platform-node';\nNodeRuntime.runMain(program);\nstart();`, errors: [{ messageId: 'outside', line: 2 }] },
        { name: 'reports runMain scheduled inside a callback', code: `import { NodeRuntime } from '@effect/platform-node';\nqueueMicrotask(() => NodeRuntime.runMain(program));`, errors: [{ messageId: 'outside', line: 2 }] },
        {
            name: 'reports aliased or preconfigured runMain invoked inside an exported function',
            code: `import { NodeRuntime } from '@effect/platform-node';\nconst launch = NodeRuntime.runMain;\nconst configured = NodeRuntime.runMain({ disableErrorReporting: true });\nexport const start = () => { launch(program); configured(program); };`,
            errors: [
                { messageId: 'outside', line: 4 },
                { messageId: 'outside', line: 4 },
            ],
        },
    ],
});
