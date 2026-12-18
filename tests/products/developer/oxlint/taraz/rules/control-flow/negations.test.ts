import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-negated-conjunction', {
    valid: [
        { name: 'ignores a negated disjunction', code: `if (!(a || b)) {}` },
        { name: 'ignores a double negation', code: `if (!!(a && b)) {}` },
        { name: 'ignores an argument holding an inner negation', code: `consume(!(a && !b))` },
        { name: 'ignores a value holding a deeper negation', code: `const x = !(a && (b || !c))` },
        { name: 'ignores a shadowed Boolean', code: `function f(Boolean) { return Boolean(!(!a && b)) }` },
        { name: 'ignores a bitwise complement', code: `if (~(a && b)) {}` },
    ],
    invalid: [
        { name: 'distributes negation over a conjunction', code: `if (!(a && b)) {}`, output: `if (!a || !b) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'flips nested equality and double negations inside boolean tests', code: `if (!(!a && (b !== c && !d))) {}`, output: `if (a || b === c || d) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'preserves boolean coercion in value and nullish-coalescing contexts', code: `if (!(!a && !b) ?? c) {}`, output: `if ((!!a || !!b) ?? c) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'keeps NaN-sensitive ordering and lower-precedence parentheses', code: `const x = !(a >= NaN && (b ? c : d) && (e = f()))`, output: `const x = !(a >= NaN) || !(b ? c : d) || !(e = f())`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'inserts required space after return! and preserves inline comments', code: `function f() { return!(a /* === */ === "&&" && (/* keep */ b)) }`, output: `function f() { return a /* === */ !== "&&" || !(/* keep */ b) }`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'skips autofix when stripping ! could merge with the previous line', code: `call()\n!(a && b) && c`, errors: [{ messageId: 'negated', line: 2 }] },
        {
            name: 'distributes deeply nested conjunctions without overflowing',
            code: `!(a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (a && (b)))))))))))))))))))))))))))))))))`,
            output: `!a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !a || !b`,
            errors: [{ messageId: 'negated', line: 1 }],
        },
        { name: 'keeps a boolean where a value reads a negated operand', code: `const x = c && !(!a && b)`, output: `const x = c && (!!a || !b)`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'drops a double negation it would triple', code: `const x = !(!!a && b)`, output: `const x = !a || !b`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'joins return to a name without a space', code: `function f() { return!(a===b&&c) }`, output: `function f() { return a!==b||!c }`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'joins return to an escaped name', code: `function f() { return!(\\u0061===b&&c) }`, output: `function f() { return \\u0061!==b||!c }`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'keeps a comment inside a nested group', code: `const x = !(a && (/* group */ b && c))`, output: `const x = !a || (/* group */ !b || !c)`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'keeps parentheses around a leading object and a line comment', code: `const f = () => !({}.x === a && b // why\n)`, output: `const f = () => ({}.x !== a || !b // why\n)`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'skips autofix when a type assertion could continue the previous line', code: `run()\n!(<number>x === 1 && b)`, errors: [{ messageId: 'negated', line: 2 }] },
    ],
});

testRule('no-negated-disjunction', {
    valid: [
        { name: 'ignores a negated conjunction', code: `if (!(a && b)) {}` },
        { name: 'ignores a double negation', code: `if (!!(a || b)) {}` },
        { name: 'ignores a nullish operand', code: `if (!(a ?? b)) {}` },
        { name: 'ignores an argument holding an inner negation', code: `consume(!(a || !b))` },
        { name: 'skips mixed && and || unless enforceForMixedOperators is enabled', code: `if (!(a || b && c)) {}` },
        { name: 'ignores mixed operators deeper in the chain', code: `if (!((a) && b || c || d)) {}` },
    ],
    invalid: [
        { name: 'distributes negation over a disjunction', code: `if (!(a || b)) {}`, output: `if (!a && !b) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'reports mixed operators when enforceForMixedOperators is enabled', code: `if (!(a && b || c)) {}`, output: `if (!(a && b) && !c) {}`, options: [{ enforceForMixedOperators: true }], errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'negates grouped operands, nullish expressions, and boolean literals', code: `if (!((a && b) || (c ?? d) || false)) {}`, output: `if (!(a && b) && !(c ?? d) && true) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'parenthesizes a function that would start the exported expression', code: `export default !(async /* keep */ function () {} == x || y)`, output: `export default (async /* keep */ function () {} != x && !y)`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'skips autofix when stripping ! could index the previous line', code: `run()\n!([x][0] === 1 || b)`, errors: [{ messageId: 'negated', line: 2 }] },
        { name: 'parenthesizes the result before satisfies', code: `const x = !(a as string || b) satisfies boolean`, output: `const x = (!(a as string) && !b) satisfies boolean`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'drops the negation of a negated operand', code: `if (!(!a || b) && c) {}`, output: `if (a && !b && c) {}`, errors: [{ messageId: 'negated', line: 1 }] },
        { name: 'keeps line comments inside the group', code: `function f() { return !(// why\na || b // keep\n) }`, output: `function f() { return (// why\n!a && !b // keep\n) }`, errors: [{ messageId: 'negated', line: 1 }] },
    ],
});
