import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-single-use-declaration', {
    valid: [
        { name: 'allows declarations read more than once', code: `const LIMIT = 3; export const a = LIMIT; export const b = LIMIT;` },
        { name: 'allows numeric literals and compiled regular expressions', code: `const LIMIT = 3; const pattern = /x/u; export const check = (text: string) => text.length > LIMIT && pattern.test(text);` },
        { name: 'allows recursive types and interfaces referencing this', code: `type Tree<A> = { readonly value: A; readonly next: readonly Tree<A>[] }; interface OfValue extends Lambda { readonly Out: this['In'] } export const a = (t: Tree<number>) => f<OfValue>(t);` },
        { name: 'allows overloaded functions and implemented base interfaces', code: `function get(key: string): string; function get(key: unknown) { return key; } interface Base { readonly value: string } export class Model implements Base { readonly value = get('x'); }` },
        { name: 'allows hot-path lookup tables and typeof queries', code: `const TAGS = new Set(['a', 'b']); const KEYS = ['a', 'b'] as const; export type Key = (typeof KEYS)[number]; export const has = (k: string) => TAGS.has(k);` },
        {
            name: 'allows satisfies-checked tables and test table inputs',
            code: `import { Schema } from 'effect'; const HUES = ['a', 'b'] as const satisfies readonly string[]; export const Hue = Schema.Literals(HUES); const ROWS = [{ input: 'a' }] as const; test.for(ROWS)('case', ({ input }) => expect(input).toBe('a'));`,
        },
        { name: 'allows a type whose referenced binding is shadowed at the reader', code: `type Key = { readonly current: typeof token }; const token = Symbol(); export const hold = (token: string, key: Key) => key;` },
    ],
    invalid: [
        { name: 'inlines a single-use string constant', code: `const LABEL = 'x';\nexport const a = (s: string) => s + LABEL;`, output: `export const a = (s: string) => s + 'x';`, errors: [{ messageId: 'singleUse', line: 1 }] },
        { name: 'quotes __proto__ when inlining into a shorthand property', code: `const __proto__ = null;\nconsume({ __proto__ });`, output: `consume({ ['__proto__']: null });`, errors: [{ messageId: 'singleUse', line: 1 }] },
        { name: 'skips autofix when inlining would create a directive prologue', code: `const hint = 'use strict';\nhint;\nconnect();`, errors: [{ messageId: 'singleUse', line: 1 }] },
        { name: 'skips autofix when removal would merge statements across ASI', code: `connect()\nconst label = 'x';\n[1].map(() => label);`, errors: [{ messageId: 'singleUse', line: 2 }] },
        { name: 'reports a single-use helper function', code: `const twice = (n: number) => n * 2;\nexport const a = (n: number) => twice(n);`, errors: [{ messageId: 'singleUse', line: 1 }] },
        { name: 'reports a single-use type alias', code: `type Box<A> = { readonly value: A };\nexport const a = (b: Box<number>) => b;`, errors: [{ messageId: 'singleUse', line: 1 }] },
        { name: 'reports a single-use interface even with this in comments or literals', code: `interface Row { /* this */ readonly word: 'this' }\nexport const a = (x: Row) => x;`, errors: [{ messageId: 'singleUse', line: 1 }] },
        { name: 'reports a single-use module array or schema read only at top level', code: `import { Schema } from 'effect';\nconst KEYS = ['a', 'b'] as const;\nexport const S = Schema.Literals(KEYS);`, errors: [{ messageId: 'singleUse', line: 2 }] },
    ],
});
