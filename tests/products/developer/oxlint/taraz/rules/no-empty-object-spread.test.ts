import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-empty-object-spread', {
    valid: [
        { name: 'allows logical AND conditional spread', code: `const out = { ...(ready && { value }) };` },
        { name: 'allows ternary spread when both branches contribute fields', code: `const out = { ...(ready ? { value } : { failed }) };` },
        { name: 'ignores ternary spread in call arguments', code: `call(...(ready ? args : {}));` },
    ],
    invalid: [
        { name: 'reports empty fallback object without autofix for non-boolean tests', code: `const out = { ...(ready ? { value } : {}) };`, errors: [{ messageId: 'empty', line: 1 }] },
        { name: 'fixes empty consequent by negating a boolean comparison', code: `const out = { ...(x === undefined ? {} : { x }) };`, output: `const out = { ...(x !== undefined && { x }) };`, errors: [{ messageId: 'empty', line: 1 }] },
    ],
});
