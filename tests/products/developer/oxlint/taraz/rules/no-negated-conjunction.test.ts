import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-negated-conjunction', {
    valid: [
        { name: 'ignores negated disjunctions and double negations', code: `if (!(a || b)) {} if (!!(a && b)) {}` },
        { name: 'ignores non-boolean contexts containing an inner negation', code: `consume(!(a && !b)); const x = !(a && (b || !c));` },
        { name: 'ignores shadowed Boolean calls and bitwise complement', code: `function f(Boolean) { return Boolean(!(!a && b)); } if (~(a && b)) {}` },
    ],
    invalid: [
        { name: 'distributes negation over a conjunction', code: `if (!(a && b)) {}`, output: `if (!a || !b) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'flips nested equality and double negations inside boolean tests', code: `if (!(!a && (b !== c && !d))) {}`, output: `if (a || b === c || d) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'preserves boolean coercion in value and nullish-coalescing contexts', code: `if (!(!a && !b) ?? c) {}`, output: `if ((!!a || !!b) ?? c) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'keeps NaN-sensitive ordering and lower-precedence parentheses', code: `const x = !(a >= NaN && (b ? c : d) && (e = f()))`, output: `const x = !(a >= NaN) || !(b ? c : d) || !(e = f())`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'inserts required space after return! and preserves inline comments', code: `function f() { return!(a /* === */ === "&&" && (/* keep */ b)) }`, output: `function f() { return a /* === */ !== "&&" || !(/* keep */ b) }`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'skips autofix when stripping ! could merge with the previous line', code: `call()\n!(a && b) && c`, errors: [{ messageId: 'negated', line: 2 }] },
        { name: 'distributes deeply nested conjunctions without overflowing', code: `!(${'a && ('.repeat(32)}b${')'.repeat(33)}`, output: `${'!a || '.repeat(32)}!b`, errors: [{ messageId: 'negated', line: 1 }] },
    ],
});
