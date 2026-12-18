import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-packed-binding', {
    valid: [
        { name: 'allows destructuring with rest elements', code: `const [first, ...rest] = [head, second, third]; const { a, ...others } = { a: 1, b: 2 };` },
        { name: 'allows nested patterns and defaults', code: `const [{ id }, text = defaultText] = [record, raw];` },
        { name: 'allows literals checked by satisfies', code: `const [tag, row] = ['start', read()] satisfies Request; const { a, b } = { a: 1, b: 2 } satisfies Pair;` },
        { name: 'allows object literals with methods or prototype specification', code: `const { count, read } = { count: 0, read() { return this.count; } }; const { a, b } = { __proto__: model, a: 1, b: 2 };` },
    ],
    invalid: [
        { name: 'suggests unpacking a tuple literal with as const', code: `const [a, b] = [1, two()] as const;`, errors: [{ messageId: 'packed', line: 1, suggestions: [{ messageId: 'packed', output: `const a = 1;\nconst b = two();` }] }] },
        { name: 'reports dropped elements in an unpacked tuple literal', code: `const [name] = [reader.text(), reader.text()];`, errors: [{ messageId: 'dropped', line: 1 }] },
        { name: 'suggests unpacking an object literal while preserving renames', code: `const { path: name, size } = { path: readPath(), size: readSize() } as const;`, errors: [{ messageId: 'packed', line: 1, suggestions: [{ messageId: 'packed', output: `const name = readPath();\nconst size = readSize();` }] }] },
        { name: 'reports dropped fields in an unpacked object literal', code: `const { size } = { path: readPath(), size: readSize() };`, errors: [{ messageId: 'dropped', line: 1 }] },
    ],
});
