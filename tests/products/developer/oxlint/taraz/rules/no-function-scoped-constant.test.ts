import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-function-scoped-constant', {
    valid: [
        { name: 'allows schemas parameterized by function arguments or deferred in suspend', code: `import { Schema } from 'effect'; const of = <A>(item: A) => Schema.Struct({ item }); const Tree = Schema.Struct({ next: Schema.suspend(() => Schema.Array(Tree)) });` },
        { name: 'allows stateful g/y regular expressions, regex literals, and dynamic flags', code: `const pattern = 'x'; export const a = (text) => new RegExp(pattern, 'g').test(text); export const b = (text) => /x/u.test(text); export const c = (text, flags) => RegExp('x', flags).exec(text);` },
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
    ],
});
