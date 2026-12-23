import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('error-class-name', {
    valid: [
        { name: 'allows Schema.TaggedError classes ending in Error', code: `import { Schema } from 'effect'; class ReadError extends Schema.TaggedError<ReadError>()('ReadError', {}) {}` },
        { name: 'ignores TaggedError of another package', code: `import { Schema } from 'other'; class Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}` },
        { name: 'ignores a base class a function chooses', code: `import { Schema } from 'effect'; class Missing extends choose(Schema.TaggedError) {}` },
    ],
    invalid: [
        {
            name: 'suggests appending Error to a private Schema.TaggedError class and its self type argument',
            code: `import { Schema } from 'effect';\nclass Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`,
            errors: [{ messageId: 'suffix', line: 2, suggestions: [{ messageId: 'suffix', output: `import { Schema } from 'effect';\nclass MissingError extends Schema.TaggedError<MissingError>()('Missing', {}) {}` }] }],
        },
        {
            name: 'suggests appending Error when extending a local base constant built from Schema.TaggedError',
            code: `import * as Runtime from 'effect';\nconst Base = Runtime.Schema.TaggedError<Missing>()('Missing', {});\nclass Missing extends Base {}`,
            errors: [{ messageId: 'suffix', line: 3, suggestions: [{ messageId: 'suffix', output: `import * as Runtime from 'effect';\nconst Base = Runtime.Schema.TaggedError<MissingError>()('Missing', {});\nclass MissingError extends Base {}` }] }],
        },
        { name: 'reports an exported error class without emitting a rename suggestion', code: `import { Schema } from 'effect';\nexport class Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`, errors: [{ messageId: 'suffix', line: 2, suggestions: null }] },
        {
            name: 'suggests the suffix for a class of Data.TaggedError',
            code: `import { Data } from 'effect';\nclass Missing extends Data.TaggedError('Missing')<{}> {}`,
            errors: [{ messageId: 'suffix', line: 2, suggestions: [{ messageId: 'suffix', output: `import { Data } from 'effect';\nclass MissingError extends Data.TaggedError('Missing')<{}> {}` }] }],
        },
    ],
});

testRule('no-catch-all-before-union-member', {
    valid: [
        { name: 'accepts a catch-all listed last', code: `import { Schema } from 'effect'; Schema.Union([Schema.String, Schema.Unknown]);` },
        { name: 'accepts a catch-all followed by Schema.Never alone', code: `import { Schema } from 'effect'; Schema.Union([Schema.Unknown, Schema.Never]);` },
        { name: 'accepts a catch-all after a spread literal', code: `import { Schema } from 'effect'; Schema.Union([...[Schema.String], Schema.Unknown]);` },
        { name: 'accepts a catch-all in a oneOf union', code: `import { Schema } from 'effect'; Schema.Union([Schema.Unknown, Schema.String], { mode: 'oneOf' });` },
        { name: 'accepts a catch-all in a union whose held options say oneOf', code: `import { Schema } from 'effect'; const options = { mode: 'oneOf' } as const; Schema.Union([Schema.Void, Schema.String], options);` },
        { name: 'accepts a catch-all in a union with options from a parameter', code: `import { Schema } from 'effect'; const make = (options) => Schema.Union([Schema.Unknown, Schema.String], options);` },
        { name: 'accepts a catch-all before a spread of other members', code: `import { Schema } from 'effect'; Schema.Union([Schema.Unknown, ...rest]);` },
        { name: 'allows non-Effect Schema.Union calls', code: `import { Schema } from 'other'; Schema.Union([Schema.Unknown, Schema.String]);` },
    ],
    invalid: [
        {
            name: 'suggests moving Schema.Unknown after specific union members',
            code: `import { Schema } from 'effect';\nSchema.Union([Schema.Unknown, Schema.String]);`,
            errors: [{ messageId: 'shadowed', line: 2, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([Schema.String, Schema.Unknown]);` }] }],
        },
        {
            name: 'suggests reordering Schema.Void in a referenced const tuple passed with mode anyOf',
            code: `import { Schema } from 'effect';\nconst members = [Schema.Void, Schema.DateTimeUtcFromString] as const;\nSchema.Union(members, { mode: 'anyOf' });`,
            errors: [{ messageId: 'shadowed', line: 2, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nconst members = [Schema.DateTimeUtcFromString, Schema.Void] as const;\nSchema.Union(members, { mode: 'anyOf' });` }] }],
        },
        {
            name: 'suggests moving an aliased catch-all schema to the end of the union',
            code: `import { Schema } from 'effect';\nconst Fallback = Schema.Unknown;\nSchema.Union([Fallback, Schema.Array(Schema.String)]);`,
            errors: [{ messageId: 'shadowed', line: 3, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nconst Fallback = Schema.Unknown;\nSchema.Union([Schema.Array(Schema.String), Fallback]);` }] }],
        },
        {
            name: 'suggests moving a catch-all out of a spread literal',
            code: `import { Schema } from 'effect';\nSchema.Union([...[Schema.Unknown], Schema.DateTimeUtcFromString]);`,
            errors: [{ messageId: 'shadowed', line: 2, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([...[Schema.DateTimeUtcFromString], Schema.Unknown]);` }] }],
        },
        {
            name: 'suggests moving a catch-all into a spread literal',
            code: `import { Schema } from 'effect';\nSchema.Union([Schema.Unknown, ...[Schema.String]]);`,
            errors: [{ messageId: 'shadowed', line: 2, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([Schema.String, ...[Schema.Unknown]]);` }] }],
        },
    ],
});

testRule('no-hidden-schema-class', {
    valid: [
        { name: 'accepts a class no exported static holds', code: `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} export const read = (row: Row) => row;` },
        { name: 'accepts a class exported beside its owner', code: `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} class Owner { static readonly Row = Row; } export { Owner, Row };` },
        { name: 'accepts a class an unexported owner holds', code: `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} class Owner { static readonly Row = Row; }` },
        { name: 'accepts a class a private static holds', code: `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} export class Owner { private static readonly Row = Row; static readonly #row = Row; }` },
        { name: 'accepts a schema value an exported static holds', code: `import { Schema } from 'effect'; const Row = Schema.Struct({}); export class Owner { static readonly Row = Row; }` },
        { name: 'allows Schema.Opaque of another package', code: `import { Schema } from 'other'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} export class Owner { static readonly Row = Row; }` },
    ],
    invalid: [
        {
            name: 'reports a private class an exported owner holds and reads',
            code: `import { Schema } from 'effect';\nclass Names extends Schema.Opaque<Names>()(Schema.Struct({ key: Schema.String })) {}\nexport class Owner { static readonly Names = Names; static read(names: Names) { return names.key; } }`,
            errors: [{ messageId: 'hidden', line: 3 }],
        },
        { name: 'reports a branded class under another key', code: `import { Schema } from 'effect';\nclass Row extends Schema.Opaque<Row, { readonly row: unique symbol }>()(Schema.Struct({})) {}\nclass Owner { static readonly Record = Row; }\nexport { Owner };`, errors: [{ messageId: 'hidden', line: 3 }] },
        {
            name: 'reports a class with a method a second value reads',
            code: `import { Schema } from 'effect';\nclass Row extends Schema.Class<Row>('Row')({}) { static empty() { return Row.make({}); } }\nconst rows = Schema.Array(Row);\nexport class Owner { static readonly Row = Row; }`,
            errors: [{ messageId: 'hidden', line: 4 }],
        },
        { name: 'reports a private error class', code: `import { Schema } from 'effect';\nclass ReadError extends Schema.TaggedError<ReadError>()('ReadError', {}) {}\nexport class Owner { static readonly ReadError = ReadError; }`, errors: [{ messageId: 'hidden', line: 3 }] },
    ],
});

testRule('no-redundant-schema-type', {
    valid: [
        { name: 'accepts an alias of a branded schema', code: `import { Schema } from 'effect'; const Port = Schema.Int.pipe(Schema.brand('Port')); type Port = typeof Port.Type;` },
        { name: 'accepts an exported pair of schema and type', code: `import { Schema } from 'effect'; export const Row = Schema.Struct({}); export type Row = typeof Row.Type;` },
        { name: 'accepts an alias read twice', code: `import { Schema } from 'effect'; const Spec = Schema.Struct({}); type Row = typeof Spec.Type; const copy = (row: Row): Row => row;` },
        { name: 'accepts a type read through its owner', code: `import { Schema } from 'effect'; export class Owner { static readonly Names = Schema.Struct({ key: Schema.String }); static read(names: typeof Owner.Names.Type) { return names.key; } }` },
        { name: 'accepts an exported alias of an owned schema', code: `import { Schema } from 'effect'; class Owner extends Schema.Opaque<Owner>()(Schema.Struct({})) { static readonly Names = Schema.Struct({}); } type Name = typeof Owner.Names.Type; export type { Name };` },
        { name: 'accepts an alias whose schema a reader shadows', code: `import { Schema } from 'effect'; const Row = Schema.Struct({}); type Input = typeof Row.Type; const read = (Row: string, row: Input) => row;` },
        { name: 'accepts an alias an exported interface extends', code: `import { Schema } from 'effect'; const Row = Schema.Struct({ key: Schema.String }); type Input = typeof Row.Type; export interface Nested extends Input { readonly extra: string }` },
    ],
    invalid: [
        { name: 'reports an unused private same-name typeof Type alias without autofixing', code: `import { Schema } from 'effect';\nconst Row = Schema.Struct({}).annotate({});\ntype Row = typeof Row.Type;`, errors: [{ messageId: 'paired', line: 3 }] },
        {
            name: 'fixes a single-use alias of a static readonly class schema',
            code: `import { Schema } from 'effect';\nclass Owner { static readonly Row = Schema.Struct({}); }\ntype Input = typeof Owner.Row.Type;\nconst read = (row: Input) => row;`,
            output: `import { Schema } from 'effect';\nclass Owner { static readonly Row = Schema.Struct({}); }\nconst read = (row: typeof Owner.Row.Type) => row;`,
            errors: [{ messageId: 'paired', line: 3 }],
        },
        {
            name: 'fixes a single-use alias of an annotated top-level Schema.Struct',
            code: `import { Schema } from 'effect';\nconst Model = Schema.Struct({}).annotate({});\ntype Input = typeof Model.Type;\nconst read = (row: Input) => row;`,
            output: `import { Schema } from 'effect';\nconst Model = Schema.Struct({}).annotate({});\nconst read = (row: typeof Model.Type) => row;`,
            errors: [{ messageId: 'paired', line: 3 }],
        },
        {
            name: 'fixes a single-use indexed Type alias of Schema.Literals',
            code: `import { Schema } from 'effect';\nconst Modes = Schema.Literals(['left', 'right']);\ntype Modes = (typeof Modes)['Type'];\nconst left = Modes.make('left');\nconst right = Modes.make('right');\nexport const read = (mode: Modes) => mode === left ? right : left;`,
            output: `import { Schema } from 'effect';\nconst Modes = Schema.Literals(['left', 'right']);\nconst left = Modes.make('left');\nconst right = Modes.make('right');\nexport const read = (mode: typeof Modes.Type) => mode === left ? right : left;`,
            errors: [{ messageId: 'paired', line: 3 }],
        },
        {
            name: 'fixes a single-use alias of a Schema.TaggedUnion case type',
            code: `import { Schema } from 'effect';\nconst Row = Schema.TaggedUnion({ Data: { id: Schema.String } });\ntype Event = typeof Row.cases.Data.Type;\nexport const read = (row: Event) => row.id;`,
            output: `import { Schema } from 'effect';\nconst Row = Schema.TaggedUnion({ Data: { id: Schema.String } });\nexport const read = (row: typeof Row.cases.Data.Type) => row.id;`,
            errors: [{ messageId: 'paired', line: 3 }],
        },
    ],
});

testRule('prefer-schema-tag', {
    valid: [
        { name: 'accepts a decoding default alone', code: `import { Schema, Effect } from 'effect'; Schema.Literal('A').pipe(Schema.withDecodingDefaultKey(Effect.succeed('A')));` },
        { name: 'accepts a literal built by a call', code: `import { Schema, Effect } from 'effect'; Schema.Literal(value()).pipe(Schema.withConstructorDefault(Effect.succeed(value())));` },
        { name: 'accepts a step between the literal and its default', code: `import { Schema, Effect } from 'effect'; Schema.Literal('A').pipe(customize, Schema.withConstructorDefault(Effect.succeed('A')));` },
        { name: 'distinguishes zero from negative zero', code: `import { Schema, Effect } from 'effect'; Schema.Literal(0).pipe(Schema.withConstructorDefault(Effect.succeed(-0)));` },
        { name: 'distinguishes a bigint from a number', code: `import { Schema, Effect } from 'effect'; Schema.Literal(1n).pipe(Schema.withConstructorDefault(Effect.succeed(1)));` },
        { name: 'allows unimported Effect.succeed in constructor default', code: `import { Schema } from 'effect'; Schema.Literal(true).pipe(Schema.withConstructorDefault(Effect.succeed(true)));` },
    ],
    invalid: [
        {
            name: 'fixes piped Schema.Literal with matching constructor default to Schema.tag and drops unused Effect import',
            code: `import { Schema, Effect } from 'effect'; Schema.Literal('A').pipe(Schema.withConstructorDefault(Effect.succeed('A' as const)));`,
            output: `import { Schema } from 'effect'; Schema.tag('A');`,
            errors: [{ messageId: 'tag', line: 1 }],
        },
        {
            name: 'fixes curried Schema.withConstructorDefault(Effect.succeed)(Schema.Literal) to Schema.tag',
            code: `import { Schema, Effect } from 'effect';\nSchema.withConstructorDefault(Effect.succeed('A' as const))(Schema.Literal('A'));`,
            output: `import { Schema } from 'effect';\nSchema.tag('A');`,
            errors: [{ messageId: 'tag', line: 2 }],
        },
        {
            name: 'fixes pipe() over submodule imports while preserving later pipe stages',
            code: `import { pipe } from 'effect'; import { Literal, withConstructorDefault } from 'effect/Schema'; import { succeed } from 'effect/Effect'; const value = 5; pipe(Literal(value), withConstructorDefault(succeed(5)), map);`,
            output: `import { Schema, pipe } from 'effect';   const value = 5; pipe(Schema.tag(value), map);`,
            errors: [{ messageId: 'tag', line: 1 }],
        },
        {
            name: 'preserves Schema.withDecodingDefaultKey when rewriting constructor default to Schema.tag',
            code: `import { Schema, Effect } from 'effect'; Schema.Literal(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1 as const)));`,
            output: `import { Schema, Effect } from 'effect'; Schema.withDecodingDefaultKey(Schema.tag(1), Effect.succeed(1));`,
            errors: [{ messageId: 'tag', line: 1 }],
        },
        {
            name: 'matches statically equal bigint constants expressed in different radices',
            code: `import { Schema, Effect } from 'effect';\nconst version = 0x10n;\nSchema.Literal(version).pipe(Schema.withConstructorDefault(Effect.succeed(16n)));`,
            output: `import { Schema } from 'effect';\nconst version = 0x10n;\nSchema.tag(version);`,
            errors: [{ messageId: 'tag', line: 3 }],
        },
    ],
});
