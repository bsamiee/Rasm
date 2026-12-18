import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-range-by-last-index', {
    valid: [
        { name: 'allows direct inclusive upper bounds', code: `import { Array } from 'effect'; Array.range(0, n);` },
        { name: 'allows statically known non-empty bounds and non-empty tuples', code: `import { Array } from 'effect'; const n = 5; Array.range(0, n - 1); const walk = (rows: readonly [string, ...string[]]) => Array.range(0, rows.length - 1);` },
        { name: 'allows length minus one guarded by a positive length check', code: `import { Array } from 'effect'; const walk = (rows: readonly string[]) => rows.length > 0 ? Array.range(0, rows.length - 1) : [];` },
        { name: 'ignores shadowed Array bindings', code: `const Array = { range }; Array.range(0, n - 1);` },
    ],
    invalid: [
        { name: 'reports an unguarded n - 1 upper bound', code: `import { Array } from 'effect'; Array.range(0, n - 1);`, errors: [{ messageId: 'range', line: 1 }] },
        { name: 'reports a named range import from effect/Array', code: `import { range } from 'effect/Array'; range(2, finish - 1);`, errors: [{ messageId: 'range', line: 1 }] },
        {
            name: 'suggests array keys for a possibly empty tuple length minus one',
            code: `import { Array } from 'effect';\nconst walk = (rows: readonly [first?: string]) => Array.range(0, rows.length - 1);`,
            errors: [{ messageId: 'range', line: 2, suggestions: [{ messageId: 'range', output: `const walk = (rows: readonly [first?: string]) => [...rows.keys()];` }] }],
        },
    ],
});
