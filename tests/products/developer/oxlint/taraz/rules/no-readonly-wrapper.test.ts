import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-readonly-wrapper', {
    valid: [
        { name: 'allows Readonly around records, object types, and union types', code: `type A = Readonly<Record<string, number>>; type B<T> = Readonly<T[] | number[]>; type C = Readonly<{ a: string; readonly b: number }>;` },
        { name: 'allows Readonly when shadowed by a local type alias, import, or generic type parameter', code: `type Readonly<T> = { value: T }; type A = Readonly<string[]>;` },
        { name: 'allows imported Readonly type', code: `import type { Readonly } from 'other'; type A = Readonly<string[]>;` },
        { name: 'allows generic parameter named Readonly', code: `const read = <Readonly>() => { type A = Readonly<string[]>; };` },
    ],
    invalid: [
        { name: 'fixes Readonly wrapping an array type directly to readonly', code: `type Words = Readonly<string[]>;`, output: `type Words = readonly string[];`, errors: [{ messageId: 'sequence', line: 1 }] },
        { name: 'parenthesizes readonly tuple when nested inside an outer array type', code: `type Word = Readonly<[first: string, ...rest: string[]]>[];`, output: `type Word = (readonly [first: string, ...rest: string[]])[];`, errors: [{ messageId: 'sequence', line: 1 }] },
        { name: 'parenthesizes readonly array when used as an indexed access object type', code: `type Word = Readonly<string[]>[number];`, output: `type Word = (readonly string[])[number];`, errors: [{ messageId: 'sequence', line: 1 }] },
        { name: 'strips duplicate Readonly around an already-readonly tuple without doubling readonly', code: `type Word = Readonly<readonly [string, number]>[];`, output: `type Word = (readonly [string, number])[];`, errors: [{ messageId: 'sequence', line: 1 }] },
        { name: 'reports Readonly around an array without autofixing when removing the wrapper would drop a comment', code: `type Word = Readonly</* Retained */ string[]>;`, errors: [{ messageId: 'sequence', line: 1 }] },
    ],
});
