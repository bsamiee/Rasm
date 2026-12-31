import { type Array, Data, type Duration, Option, Schema } from 'effect';
import type { Column } from '#/schema/column';

// --- [TYPES] ---------------------------------------------------------------------------

const ReferentialAction = Schema.Literals(['NO ACTION', 'RESTRICT', 'CASCADE', 'SET NULL', 'SET DEFAULT']);

class TableDefinition extends Data.Class<{
    readonly name: string;
    readonly renamedFrom: Option.Option<string>;
    readonly key: Array.NonEmptyReadonlyArray<string>;
    readonly columns: readonly Column[];
    readonly indexes: readonly {
        readonly keys: Array.NonEmptyReadonlyArray<{ readonly column: string; readonly casefold: boolean }>;
        readonly unique: boolean;
        readonly include: readonly string[];
        readonly where: ReturnType<typeof Column.Generated.Where>['where'];
        readonly method: 'btree' | 'gin' | 'gist' | 'brin';
        readonly parts: readonly string[];
    }[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string; readonly key: Array.NonEmptyReadonlyArray<string>; readonly onDelete: typeof ReferentialAction.Type }[];
    readonly fulltext: Option.Option<{ readonly columns: Array.NonEmptyReadonlyArray<Column>; readonly tokenizer: Data.TaggedEnum<{ Trigram: object; Words: { readonly configuration: string; readonly filters: readonly string[]; readonly tokenize: string } }> }>;
    readonly withoutRowid: boolean;
    readonly tenant: Option.Option<{ readonly column: Column; readonly setting: string }>;
    readonly mergeTree: { readonly ttl: Option.Option<{ readonly column: string; readonly after: Duration.Duration }>; readonly version: Option.Option<string>; readonly codecs: Readonly<Record<string, Array.NonEmptyReadonlyArray<string>>> };
    readonly retired: { readonly columns: readonly string[]; readonly indexes: readonly (readonly string[])[] };
}> {
    static readonly ReferentialAction = ReferentialAction;
    static readonly comparisons = { gt: '>', gte: '>=', lt: '<', lte: '<=' } as const;

    readonly #columnsByName = new Map(this.columns.map((column) => [column.name, column]));

    column(name: string) {
        return Option.fromUndefinedOr(this.#columnsByName.get(name));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TableDefinition };
