import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-chained-assertion', {
    valid: [
        { name: 'accepts as const', code: `const point = [1, 2] as const;` },
        { name: 'accepts as const checked by satisfies', code: `const args = ({ a: 1 } as const) satisfies Input;` },
        { name: 'accepts one assertion', code: `const read = value as Input;` },
    ],
    invalid: [
        { name: 'reports the outer assertion over the complete chain', code: `const row = value as unknown as Row;`, errors: [{ messageId: 'chain', line: 1, column: 12, endLine: 1, endColumn: 35 }] },
        { name: 'reports chained angle-bracket assertions', code: `const row = <Row><unknown>value;`, errors: [{ messageId: 'chain', line: 1 }] },
        { name: 'reports mixed angle-bracket and multi-step as assertion chains once', code: `const row = (<unknown>value) as object as Row;`, errors: [{ messageId: 'chain', line: 1 }] },
    ],
});

testRule('no-erased-literal', {
    valid: [
        { name: 'accepts unknown over a call', code: `const payload: unknown = parse(raw);` },
        { name: 'accepts a literal checked by satisfies', code: `const payload = { id: 42 } satisfies object;` },
        { name: 'accepts a mutable binding that later holds a different type', code: `let value: unknown = { id: 42 }; value = 'reset';` },
    ],
    invalid: [
        { name: 'fixes unknown type annotation erasing a const object literal', code: `const payload: unknown = { id: 42 };`, output: `const payload = { id: 42 };`, errors: [{ messageId: 'erased', line: 1 }] },
        { name: 'fixes object type annotation erasing a const array literal', code: `const payload: object = [1, 2];`, output: `const payload = [1, 2];`, errors: [{ messageId: 'erased', line: 1 }] },
    ],
});

testRule('no-readonly-wrapper', {
    valid: [
        { name: 'accepts Readonly around a record', code: `type A = Readonly<Record<string, number>>;` },
        { name: 'accepts Readonly around a union of arrays', code: `type A<T> = Readonly<T[] | number[]>;` },
        { name: 'accepts Readonly around an object type', code: `type A = Readonly<{ a: string; readonly b: number }>;` },
        { name: 'ignores a local type named Readonly', code: `type Readonly<T> = { value: T }; type A = Readonly<string[]>;` },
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
