import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-negated-disjunction', {
    valid: [
        { name: 'ignores negated conjunctions, double negations, and nullish coalescing', code: `if (!(a && b)) {} if (!!(a || b)) {} if (!(a ?? b)) {}` },
        { name: 'ignores non-boolean contexts with negated operands', code: `consume(!(a || !b));` },
        { name: 'skips mixed && and || unless enforceForMixedOperators is enabled', code: `if (!(a || b && c)) {}` },
    ],
    invalid: [
        { name: 'distributes negation over a disjunction', code: `if (!(a || b)) {}`, output: `if (!a && !b) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'reports mixed operators when enforceForMixedOperators is enabled', code: `if (!(a && b || c)) {}`, options: [{ enforceForMixedOperators: true }], output: `if (!(a && b) && !c) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'negates grouped operands, nullish expressions, and boolean literals', code: `if (!((a && b) || (c ?? d) || false)) {}`, output: `if (!(a && b) && !(c ?? d) && true) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'parenthesizes satisfies and statement-starting function expressions', code: `export default !(async /* keep */ function () {} == x || y)`, output: `export default (async /* keep */ function () {} != x && !y)`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'skips autofix when stripping ! could index the previous line', code: `run()\n!([x][0] === 1 || b)`, errors: [{ messageId: 'negated', line: 2 }] },
    ],
});
