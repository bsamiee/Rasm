import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-chained-assertion', {
    valid: [{ name: 'allows as const, as const satisfies, and a single type assertion', code: `const point = [1, 2] as const; const args = ({ a: 1 } as const) satisfies Input; const read = value as Input;` }],
    invalid: [
        { name: 'reports chained as assertions once on the outer assertion', code: `const row = value as unknown as Row;`, errors: [{ messageId: 'chain', line: 1 }] },
        { name: 'reports chained angle-bracket assertions', code: `const row = <Row><unknown>value;`, errors: [{ messageId: 'chain', line: 1 }] },
        { name: 'reports mixed angle-bracket and multi-step as assertion chains once', code: `const row = (<unknown>value) as object as Row;`, errors: [{ messageId: 'chain', line: 1 }] },
    ],
});
