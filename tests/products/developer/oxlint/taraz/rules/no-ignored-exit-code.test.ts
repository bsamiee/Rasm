import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-ignored-exit-code', {
    valid: [{ name: 'allows reading exitCode from ChildProcessSpawner', code: `import { ChildProcessSpawner } from 'effect/process'; function* f() { const spawner = yield* ChildProcessSpawner.ChildProcessSpawner; yield* spawner.exitCode(command); }` }],
    invalid: [
        { name: 'reports spawner.string on a yielded ChildProcessSpawner service', code: `import { ChildProcessSpawner } from 'effect/process';\nfunction* f() { const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;\nyield* spawner.string(command); }`, errors: [{ messageId: 'ignored', line: 3 }] },
        { name: 'reports spawner.lines inside ChildProcessSpawner.use', code: `import { ChildProcessSpawner } from 'effect/process';\nconst a = ChildProcessSpawner.ChildProcessSpawner.use((spawner) =>\nspawner.lines(command));`, errors: [{ messageId: 'ignored', line: 3 }] },
        { name: 'reports destructuring string directly from yielded ChildProcessSpawner', code: `import { ChildProcessSpawner } from 'effect/process';\nfunction* g() {\nconst { string } = yield* ChildProcessSpawner.ChildProcessSpawner; }`, errors: [{ messageId: 'ignored', line: 3 }] },
    ],
});
