import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-duplicate-body', {
    valid: [
        { name: 'distinguishes the order of parameters', code: `const left = (x, y) => x - y; const right = (a, b) => b - a;` },
        { name: 'distinguishes the property read', code: `const left = (x) => trim(x).name; const right = (s) => trim(s).title;` },
        { name: 'distinguishes a captured value from a parameter', code: `const left = (x) => x + start; const right = (start) => start + offset;` },
        { name: 'distinguishes keys written by shorthand', code: `const left = (n) => ({ n, cost: n * 2 }); const right = (m) => ({ m, cost: m * 2 });` },
        { name: 'distinguishes keys read by a pattern', code: `const left = ({ n }) => n * 2; const right = ({ m }) => m * 2;` },
        { name: 'distinguishes keys read by a pattern with a default', code: `const left = ({ n = 1 }) => n * 2; const right = ({ m = 1 }) => m * 2;` },
        { name: 'distinguishes parameter defaults', code: `const left = (x = 1) => x + 1; const right = (y = 2) => y + 1;` },
        { name: 'distinguishes parameter types', code: `const left = (x: string) => x.slice(2); const right = (y: string[]) => y.slice(2);` },
        { name: 'distinguishes an async function', code: `const left = async x => read(x); const right = x => read(x);` },
        { name: 'distinguishes which binding a nested callback reads', code: `const left = x => x.map(y => x.indexOf(y)); const right = xs => xs.map(x => xs.indexOf(xs));` },
        { name: 'distinguishes different ASTs with identical token sequences', code: `function first(x) { if (x) return\nvalue(x); } function second(y) { if (y) return value(y); }` },
        { name: 'ignores callbacks passed inline', code: `const first = data.map(v => Math.abs(v)); const second = more.map(x => Math.abs(x));` },
        { name: 'ignores private methods of different classes', code: `class A { private load(s) { return this.parse(s); } } class B { private load(s) { return this.parse(s); } }` },
        { name: 'ignores public methods', code: `class A { open() { return this.read(1); } start() { return this.read(1); } }` },
        { name: 'ignores overloaded private methods', code: `class A { private left(x: string): string; private left(x: unknown) { return String(x).trim(); } private right(x: number): string; private right(x: unknown) { return String(x).trim(); } }` },
        { name: 'ignores overloaded functions', code: `function first(s: string): string; function first(s: unknown) { return String(s).trim(); } function second(s: number): string; function second(s: unknown) { return String(s).trim(); }` },
        { name: 'ignores bodies that call eval', code: `function left(n) { return eval('n + 1'); } function right(k) { return eval('n + 1'); }` },
        { name: 'ignores bodies that read the name of a local function', code: `function left() { const fname = () => 1; return fname.name; } function right() { const other = () => 1; return other.name; }` },
        { name: 'ignores bodies that build an empty array', code: `const left = () => []; const right = () => [];` },
    ],
    invalid: [
        { name: 'reports an arrow function and declaration with alpha-equivalent bodies', code: `const scale = (n: number) => n * 2;\nfunction double(value: number) { return value * 2; }`, errors: [{ messageId: 'duplicate', line: 2 }] },
        { name: 'reports identical nested callback computations under renamed locals', code: `const project = (rows) => rows.map((row) => row.cost * 2);\nconst total = (items) => items.map((item) => item.cost * 2);`, errors: [{ messageId: 'duplicate', line: 2 }] },
        { name: 'reports renamed destructured bindings with matching property keys', code: `const left = ({ value: n = 1 }) => ({ cost: n * 2 });\nconst right = ({ value: m = 1 }) => ({ cost: m * 2 });`, errors: [{ messageId: 'duplicate', line: 2 }] },
        { name: 'reports duplicate private and ES-private methods on the same class', code: `class A {\n#lower(s) { return s.trim().toLowerCase(); }\nprivate normalize(text) { return text.trim().toLowerCase(); }\n}`, errors: [{ messageId: 'duplicate', line: 3 }] },
        { name: 'reports declarations that rename a block local', code: `function trim(raw) { const s = raw.trim(); return s.slice(1); }\nfunction clean(text) { const t = text.trim(); return t.slice(1); }`, errors: [{ messageId: 'duplicate', line: 2 }] },
        { name: 'reports async functions with the same body', code: `const left = async n => await read(n);\nconst right = async m => await read(m);`, errors: [{ messageId: 'duplicate', line: 2 }] },
        {
            name: 'reports each later copy of one body',
            code: `const a = n => n + 1;\nconst b = n => n + 1;\nconst c = x => x + 1;`,
            errors: [
                { messageId: 'duplicate', line: 2 },
                { messageId: 'duplicate', line: 3 },
            ],
        },
    ],
});

testRule('no-function-scoped-constant', {
    valid: [
        { name: 'accepts a schema over a parameter', code: `import { Schema } from 'effect'; const of = <A>(item: A) => Schema.Struct({ item });` },
        { name: 'accepts a schema that suspends a reference to itself', code: `import { Schema } from 'effect'; const Tree = Schema.Struct({ next: Schema.suspend(() => Schema.Array(Tree)) });` },
        { name: 'accepts a schema built in a mapFields callback', code: `import { Schema } from 'effect'; const Tree = Schema.Struct({ id: Schema.String }); const Derived = Tree.mapFields((fields) => ({ ...fields, at: Schema.Array(Schema.String) }));` },
        { name: 'accepts a schema that spreads a parameter', code: `import { Schema } from 'effect'; export const placed = <F extends Schema.Struct.Fields>(fields: F) => Schema.Struct({ ...fields, asset: Schema.String }).pipe(Schema.encodeKeys({ asset: 'assetId' }));` },
        { name: 'accepts a transform to a schema over a parameter', code: `import { pipe, Schema } from 'effect'; export const wire = (cause: typeof Schema.String) => pipe(Schema.Unknown, Schema.decodeTo(Schema.Struct({ cause })), Schema.decodeTo(Schema.Unknown));` },
        { name: 'accepts a transform applied to a parameter', code: `import { Schema } from 'effect'; export const encode = (schema: typeof Schema.Int) => Schema.encodeTo(Schema.Number)(schema);` },
        { name: 'accepts a global pattern', code: `const pattern = 'x'; export const read = (text) => new RegExp(pattern, 'g').test(text);` },
        { name: 'accepts a sticky pattern', code: `const pattern = 'x'; export const read = (text) => new RegExp(pattern, 'y').exec(text);` },
        { name: 'ignores a sticky pattern literal', code: `export const scan = (text) => /x/yu.exec(text);` },
        { name: 'ignores a pattern literal', code: `export const read = (text) => /x/u.test(text);` },
        { name: 'accepts a pattern over two literals', code: `export const read = (text) => RegExp('x', 'u').test(text);` },
        { name: 'accepts a pattern over a flags parameter', code: `export const scan = (text, flags) => RegExp('x', flags).exec(text);` },
        { name: 'accepts a pattern its maker returns', code: `const flags = 'u'; export const make = () => new RegExp('x', flags);` },
        { name: 'ignores a shadowed RegExp', code: `const source = 'x'; export const read = (text, RegExp) => RegExp(source).test(text);` },
        { name: 'accepts a pattern passed to another function', code: `export const adjust = (text) => { const pattern = /x/u; tune(pattern); return pattern.test(text); };` },
        { name: 'allows once-per-init construction inside Layer.effect', code: `import { Effect, Layer } from 'effect'; const source = 'x'; export const live = Layer.effect(Service, Effect.gen(function* () { const pattern = new RegExp(source); return (text) => pattern.test(text); }));` },
        { name: 'ignores files importing a test runner', code: `import { expect, it } from 'vitest'; import { Schema } from 'effect'; it('reads', () => { expect(Schema.decodeSync(Schema.Array(Schema.String))(['a'])).toEqual(['a']); });` },
        { name: 'allows calling decoders on module-level schemas', code: `import { Schema } from 'effect'; const Row = Schema.Struct({ id: Schema.String }); export const read = (raw) => Schema.is(Row)(raw) ? raw : Schema.decodeUnknownSync(Row)(raw);` },
    ],
    invalid: [
        {
            name: 'hoists a closed Schema declaration out of a function',
            code: `import { Schema } from 'effect';\nconst read = (raw) => {\nconst Row = Schema.Struct({ rows: Schema.Array(Schema.String) });\nreturn Row;\n};`,
            output: `import { Schema } from 'effect';\nconst Row = Schema.Struct({ rows: Schema.Array(Schema.String) });\nconst read = (raw) => {\nreturn Row;\n};`,
            errors: [{ messageId: 'rebuilt', line: 3 }],
        },
        { name: 'reports an inline schema decoder built inside a function', code: `import { pipe, Schema } from 'effect';\nexport const read = (raw) => pipe(raw, Schema.decodeUnknownSync(Schema.Array(Schema.String)));`, errors: [{ messageId: 'rebuilt', line: 2 }] },
        { name: 'reports a closed schema transform step in a pipe', code: `import { pipe, Schema } from 'effect';\nconst Row = Schema.Struct({ asset: Schema.String });\nexport const encode = (later) => pipe(Row, Schema.encodeKeys({ asset: 'assetId' }), later);`, errors: [{ messageId: 'rebuilt', line: 3 }] },
        {
            name: 'hoists a stateless RegExp built from module constants',
            code: `const source = 'x';\nexport const read = (text) => {\nconst pattern = new RegExp(source, 'u');\nreturn pattern.exec(text);\n};`,
            output: `const source = 'x';\nconst pattern = new RegExp(source, 'u');\nexport const read = (text) => {\nreturn pattern.exec(text);\n};`,
            errors: [{ messageId: 'rebuilt', line: 3 }],
        },
        { name: 'skips hoisting when the name collides with another binding in the file', code: `import { Schema } from 'effect';\nconst taken = (Row) => Row;\nexport const read = () => { const Row = Schema.Struct({ id: Schema.String }); return taken(Row); };`, errors: [{ messageId: 'rebuilt', line: 3 }] },
        { name: 'reports a closed transform applied to a closed schema', code: `import { Schema } from 'effect';\nexport const encode = () => Schema.encodeTo(Schema.Number)(Schema.Int);`, errors: [{ messageId: 'rebuilt', line: 2 }] },
        { name: 'reports a RegExp of globalThis over named flags', code: `const flags = 'iu'; export const read = (text) => globalThis.RegExp('x', flags).test(text);`, errors: [{ messageId: 'rebuilt', line: 1 }] },
    ],
});
