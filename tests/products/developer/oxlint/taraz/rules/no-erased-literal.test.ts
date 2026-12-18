import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-erased-literal', {
    valid: [{ name: 'allows unknown annotations on non-literal calls, satisfies object on literals, and let bindings', code: `const payload: unknown = parse(raw); const checked = { id: 42 } satisfies object; let value: unknown = null;` }],
    invalid: [
        { name: 'fixes unknown type annotation erasing a const object literal', code: `const payload: unknown = { id: 42 };`, output: `const payload = { id: 42 };`, errors: [{ messageId: 'erased', line: 1 }] },
        { name: 'fixes object type annotation erasing a const array literal', code: `const payload: object = [1, 2];`, output: `const payload = [1, 2];`, errors: [{ messageId: 'erased', line: 1 }] },
    ],
});
