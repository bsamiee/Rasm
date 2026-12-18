import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-redundant-schema-type', {
    valid: [
        {
            name: 'allows Schema.Opaque standalone types, branded schemas, exported schema-type pairs, and multi-use aliases',
            code: `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} const read = (row: Row) => row; const Port = Schema.Int.pipe(Schema.brand('Port')); type Port = typeof Port.Type; export const Exported = Schema.Struct({}); export type Exported = typeof Exported.Type; const Spec = Schema.Struct({}); type Input = typeof Spec.Type; const copy = (row: Input): Input => row;`,
        },
        {
            name: 'allows inline typeof Owner.Names.Type, exported type aliases, shadowed root names, and interface heritage',
            code: `import { Schema } from 'effect'; export class Owner { static readonly Names = Schema.Struct({ key: Schema.String }); static read(names: typeof Owner.Names.Type) { return names.key; } } type ExportedName = typeof Owner.Names.Type; export type { ExportedName }; const Row = Schema.Struct({ key: Schema.String }); type Shadowed = typeof Row.Type; const shadow = (Row: string, row: Shadowed) => row; type Base = typeof Row.Type; export interface Nested extends Base { readonly extra: string }`,
        },
        {
            name: 'allows Schema.Opaque classes with brands, methods, extra value reads, Context.Service owners, non-self type params, this, or intervening statements',
            code: `import { Context, Schema } from 'effect'; class Branded extends Schema.Opaque<Branded, { readonly row: unique symbol }>()(Schema.Struct({})) {} export class OwnerA { static readonly Branded = Branded; } class WithMethod extends Schema.Opaque<WithMethod>()(Schema.Struct({})) { static empty() { return WithMethod.make({}); } } export class OwnerB { static readonly WithMethod = WithMethod; } class Shared extends Schema.Opaque<Shared>()(Schema.Struct({})) {} const rows = Schema.Array(Shared); export class OwnerC { static readonly Shared = Shared; } class ServiceRow extends Schema.Opaque<ServiceRow>()(Schema.Struct({})) {} export class Store extends Context.Service<Store>()('Store', { make: (row: ServiceRow) => load(row) }) { static readonly ServiceRow = ServiceRow; } class NonSelf extends Schema.Opaque<number>()(Schema.Struct({})) {} export class OwnerD { static readonly NonSelf = NonSelf; } class UsesThis extends Schema.Opaque<UsesThis>()(Schema.Struct({ key: defaultField(this) })) {} export class OwnerE { static readonly UsesThis = UsesThis; } class Ordered extends Schema.Opaque<Ordered>()(Schema.Struct({ key: read() })) {} initialize(); export class OwnerF { static readonly Ordered = Ordered; }`,
        },
        { name: 'allows non-Effect Schema.Opaque classes forwarded to an owner', code: `import { Schema } from 'other'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} export class Owner { static readonly Row = Row; }` },
    ],
    invalid: [
        { name: 'reports an unused private same-name typeof Type alias without autofixing', code: `import { Schema } from 'effect';\nconst Row = Schema.Struct({}).annotate({});\ntype Row = typeof Row.Type;`, errors: [{ messageId: 'paired', line: 3 }] },
        {
            name: 'reports a private Schema.Opaque struct class only forwarded onto an exported owner class',
            code: `import { Schema } from 'effect';\nclass Names extends Schema.Opaque<Names>()(Schema.Struct({ key: Schema.String })) {}\nexport class Owner { static readonly Names = Names; static read(names: Names) { return names.key; } }`,
            errors: [{ messageId: 'forwarded', line: 3 }],
        },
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
