import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-effect-match', {
    valid: [{ name: 'allows a single ternary, chained ternaries on different discriminants, and calls as test subjects', code: `const width = (n) => n === 2 ? 4 : 8; const label = (a, b) => a === 1 ? 'x' : b === 2 ? 'y' : 'z'; const dynamic = next() === 1 ? 'x' : next() === 2 ? 'y' : 'z';` }],
    invalid: [
        { name: 'reports chained equality ternaries on the same identifier regardless of operand order', code: `const width = (n) => n === 2 ? 4 : 3 === n ? 8 : 16;`, errors: [{ messageId: 'dispatch', line: 1 }] },
        { name: 'reports multi-step chained ternaries on the same member discriminant once at the head', code: `const label = (row) => row.kind === 'a' ? x : row.kind === 'b' ? y : row.kind === 'c' ? z : w;`, errors: [{ messageId: 'dispatch', line: 1 }] },
    ],
});
