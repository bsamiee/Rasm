import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-imperative', {
    valid: [
        { name: 'allows counted repeat loops invoking a parameter callback with no arguments', code: `function sample(run, count) { for (let i = 1; i < count; i += 1) { run(); } return run(); } async function measure(work, n) { for (let j = 0; j < n; j++) { await work(); } }` },
        { name: 'allows a single host guard if inside an Oxlint rule visitor', code: `import { defineRule } from '@oxlint/plugins'; export const rule = defineRule({ create: (context) => ({ IfStatement: (node) => { if (node.alternate !== null) { context.report({ node }); } } }) });` },
        { name: 'allows a single host guard if inside a Symbol.dispose protocol method', code: `export class Scope extends Base { [Symbol.dispose]() { if (this.open) { this.close(); } } }` },
        {
            name: 'allows a single host guard if inside inline and bound event listeners',
            code: `element.addEventListener('keydown', ({ key }) => { if (key === 'Escape') { hide(); } }); const onKeyUp = (event: KeyboardEvent): void => { if (event.key === 'Alt') { event.preventDefault(); } }; addEventListener('keyup', onKeyUp); removeEventListener('keyup', onKeyUp);`,
        },
        {
            name: 'allows a single host guard if calling Unsafe Effect boundary primitives',
            code: `import { Deferred, Effect } from 'effect'; import { offerUnsafe } from 'effect/Queue'; register({ onAdd: () => { if (ready()) { Deferred.doneUnsafe(opened, Effect.void); } } }); element.addEventListener('message', (event) => { if (wanted(event)) { offerUnsafe(queue, event); } });`,
        },
        { name: 'allows top-level import.meta.main entrypoint guard', code: `import { Effect } from 'effect'; import { NodeRuntime } from '@effect/platform-node/NodeRuntime'; export const io = 1; if (import.meta.main) { NodeRuntime.runMain(Effect.gen(function* () { return yield* Effect.succeed(io); })); }` },
        { name: 'allows a single guard if inside a void-typed procedure or non-array host callback', code: `export const Api = { write: (key: string): void => { if (key !== '') { store(key); } } }; host.forEach((item) => { if (item.ok) { report(item); } });` },
    ],
    invalid: [
        { name: 'reports mutable let declarations outside loop headers', code: `let a = 1;`, errors: [{ messageId: 'binding', line: 1 }] },
        {
            name: 'reports for-of and while loops',
            code: `for (const b of c) d(b);\nwhile (e) f();`,
            errors: [
                { messageId: 'loop', line: 1 },
                { messageId: 'loop', line: 2 },
            ],
        },
        { name: 'reports indexed for loop passing an element argument', code: `function visit(run, values) { for (let i = 0; i < values.length; i++) { run(values[i]); } }`, errors: [{ messageId: 'loop', line: 1 }] },
        {
            name: 'reports counted for loop with multiple statements or non-parameter callee',
            code: `function drain(run, n) { for (let i = 0; i < n; i++) { run(); clear(); } }\nfunction poll(n) { for (let i = 0; i < n; i++) { fetch(); } }`,
            errors: [
                { messageId: 'loop', line: 1 },
                { messageId: 'loop', line: 2 },
            ],
        },
        { name: 'reports chained if-else-if in host procedure position once on the head if', code: `if (a) { b(); } else if (c) { d(); }`, errors: [{ messageId: 'host', line: 1 }] },
        { name: 'reports early return guard inside a host listener callback', code: `element.addEventListener('click', () => {\nif (busy) { return; }\nrun();\n});`, errors: [{ messageId: 'host', line: 2 }] },
        { name: 'fixes value-returning if followed by return into a ternary', code: `export const f = (x: number) => {\nif (x > 1) { return 1; }\nreturn 2;\n};`, output: `export const f = (x: number) => {\nreturn x > 1 ? 1 : 2;\n};`, errors: [{ messageId: 'value', line: 2 }] },
        {
            name: 'classifies value-returning if testing Deferred.isDoneUnsafe as value rather than effect',
            code: `import { Deferred } from 'effect';\nexport const choose = () => { if (Deferred.isDoneUnsafe(ready)) { return 'ready'; } return 'waiting'; };`,
            output: `import { Deferred } from 'effect';\nexport const choose = () => { return Deferred.isDoneUnsafe(ready) ? 'ready' : 'waiting'; };`,
            errors: [{ messageId: 'value', line: 2 }],
        },
        { name: 'reports switch returning literal branches as value', code: `const choose = (kind: 'file' | 'directory') => {\nswitch (kind) { case 'file': return 'open'; default: return 'walk'; }\n};`, errors: [{ messageId: 'value', line: 2 }] },
        {
            name: 'reports early return yield* inside Effect.fnUntraced without autofixing when no trailing return follows',
            code: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (dryRun: boolean) {\nif (dryRun) { return yield* Effect.log('dry'); }\nyield* write;\n});`,
            errors: [{ messageId: 'effect', line: 3 }],
        },
        {
            name: 'fixes conditional yield* inside Effect.fnUntraced to yield* ternary with Effect.void',
            code: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (changed: boolean) {\nif (changed) { yield* write; }\n});`,
            output: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (changed: boolean) {\nyield* changed ? write : Effect.void;\n});`,
            errors: [{ messageId: 'effect', line: 3 }],
        },
        { name: 'reports import.meta.main guard when it adds an else branch', code: `import { Effect } from 'effect';\nif (import.meta.main) { run(Effect.succeed(1)); } else { load(); }`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports non-Unsafe Effect carrier call inside a host callback as effect', code: `import { Deferred } from 'effect';\nregister({ onAdd: () => { if (ready()) { run(Deferred.succeed(opened, true)); } } });`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports if inside typed array forEach callback as traversal', code: `const visit = (items: readonly Item[]) => items.forEach((item) => {\nif (item.ok) { report(item); }\n});`, errors: [{ messageId: 'traversal', line: 2 }] },
        { name: 'reports if inside Effect Array.forEach callback as traversal', code: `import { Array } from 'effect';\nArray.forEach(items, (item) => {\nif (item.ok) { report(item); }\n});`, errors: [{ messageId: 'traversal', line: 3 }] },
    ],
});
