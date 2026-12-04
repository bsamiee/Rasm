import { Array, Effect, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const refusals = {
    unbounded: 'Schema.Number without isFinite stores differently per engine',
    mixed: 'union mixes encoded kinds one column type cannot store',
    reserved: 'names a SQLite rowid alias',
    generatedKey: 'PostgreSQL refuses generated column in key or reference',
    tenant: 'tenant scope needs PostgreSQL row security',
    search: 'FTS5 search needs one integer key column as rowid',
    casefold: 'SQLite NOCASE folds ASCII alone, declare isAscii',
    opclass: 'index method has no operator class for column kind',
    generated: 'rebuild drops undeclared generated column',
    retained: 'rebuild drops undeclared column constraints',
    invalid: 'default or predicate value fails its column schema',
    mergeTree: 'MergeTree options need ClickHouse',
    reference: 'ClickHouse has no foreign key',
    unique: 'ClickHouse has no unique, partial, or gist index',
    fulltext: 'text search needs SQLite or PostgreSQL',
    collection: 'ClickHouse collection column takes no Nullable, default, or JSON path generated column',
    mergeTreeColumn: 'mergeTree expires takes an instant column, version an integer or instant, codecs a stored one',
};

// --- [MODELS] --------------------------------------------------------------------------

const Reason = Schema.TaggedUnion({ Unsupported: { refusal: Schema.Literals(Record.keys(refusals)) }, Required: {}, Retype: {}, RetainedReference: { target: Schema.String } });
const describe = Reason.match({
    Unsupported: ({ refusal }) => refusals[refusal],
    Required: () => 'required, add default for existing rows',
    Retype: () => 'stored definition differs, declare retype',
    RetainedReference: ({ target }) => `references dropped table ${target}`,
});

// --- [ERRORS] --------------------------------------------------------------------------

class ReconcileError extends Schema.TaggedError<ReconcileError, { readonly brand: unique symbol }>()('ReconcileError', { findings: Schema.NonEmptyArray(Schema.Struct({ table: Schema.String, columns: Schema.NonEmptyArray(Schema.String), reason: Reason })), message: Schema.String }) {
    static readonly raise = (findings: readonly ReconcileError['findings'][number][]) => (Array.isReadonlyArrayNonEmpty(findings) ? ReconcileError.make({ findings, message: findings.map(({ table, columns, reason }) => `${table} (${columns.join(', ')}) ${describe(reason)}`).join('\n') }) : Effect.void);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReconcileError };
