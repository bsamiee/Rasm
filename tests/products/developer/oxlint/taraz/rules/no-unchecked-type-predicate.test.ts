import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-unchecked-type-predicate', {
    valid: [
        {
            name: 'allows predicates witnessed by a key, array, constrained array, narrowing input, or explicit this parameter',
            code: `const byKey = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value); const inArray = <A>(values: readonly A[], value: unknown): value is A => values.some((item) => Object.is(item, value)); const inSubtype = <A, Items extends readonly A[]>(items: Items, value: unknown): value is A => items.some((item) => Object.is(item, value)); const narrow = <A>(input: A | undefined): input is A => input !== undefined; function onThis<A>(this: { test: (input: unknown) => input is A }, input: unknown): input is A { return this.test(input); }`,
        },
        {
            name: 'allows predicates witnessed by a predicate or assertion callback, never constraints, and ambient declarations',
            code: `const viaGuard = <A>(value: unknown, check: (input: unknown) => input is A): value is A => check(value); function viaAssert<A>(value: unknown, check: (input: unknown) => asserts input is A): value is A { check(value); return true; } const impossible = <A extends never>(value: unknown): value is A => false; declare function external<A>(value: unknown): value is A;`,
        },
    ],
    invalid: [
        {
            name: 'reports type predicates and assertion functions with no parameter witnessing the type parameter',
            code: `const a = <A>(value: unknown): value is A => value !== null;\nconst b = <A extends { name: string }>(value: unknown): value is A => value !== null;\nfunction check<A extends string>(value: unknown): asserts value is A { if (typeof value !== 'string') throw new Error(); }`,
            errors: [
                { messageId: 'unchecked', line: 1 },
                { messageId: 'unchecked', line: 2 },
                { messageId: 'unchecked', line: 3 },
            ],
        },
        {
            name: 'reports predicates whose witness parameter is unused, only used in a type query, erased by unknown, or void-discarded',
            code: `const unused = <A>(value: unknown, witness: readonly A[]): value is A => typeof value === 'string';\nfunction typeOnly<A>(value: unknown, witness: readonly A[]): value is A { type Witness = typeof witness; return typeof value === 'string'; }\nconst erased = <A>(value: unknown | A): value is A => typeof value === 'string';\nconst voided = <A>(value: unknown, items: readonly A[]): value is A => (void items, typeof value === 'string');`,
            errors: [
                { messageId: 'unchecked', line: 1 },
                { messageId: 'unchecked', line: 2 },
                { messageId: 'unchecked', line: 3 },
                { messageId: 'unchecked', line: 4 },
            ],
        },
        {
            name: 'reports predicates that only inspect array .length, discard a predicate witness call, or ignore a this witness',
            code: `const lengthOnly = <A>(value: unknown, items: readonly A[]): value is A => items.length > 0 && typeof value === 'string';\nconst readonlyLength = <A>(value: unknown, items: ReadonlyArray<A>): value is A => items.length > 0;\nconst ignoredCheck = <A>(value: unknown, check: (input: unknown) => input is A): value is A => { check(value); return true; };\nfunction unusedThis<A>(this: { test: (input: unknown) => input is A }, input: unknown): input is A { return typeof input === 'string'; }`,
            errors: [
                { messageId: 'unchecked', line: 1 },
                { messageId: 'unchecked', line: 2 },
                { messageId: 'unchecked', line: 3 },
                { messageId: 'unchecked', line: 4 },
            ],
        },
    ],
});
