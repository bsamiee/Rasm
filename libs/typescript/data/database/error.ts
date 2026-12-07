import { Array, Effect, ErrorReporter, Option, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const refusals = {
    unbounded: 'Schema.Number without isFinite stores differently per engine',
    mixed: 'union mixes encoded kinds one column type cannot store',
    reserved: 'column names a SQLite rowid alias',
    generatedKey: 'generated column unsupported in key or reference',
    tenant: 'tenant scope requires PostgreSQL row security',
    search: 'FTS5 search requires one integer key column as rowid',
    casefold: 'SQLite NOCASE folds ASCII only; declare isAscii',
    opclass: 'index method has no operator class for column kind',
    generated: 'rebuild drops undeclared generated column',
    retained: 'rebuild drops undeclared column constraints',
    invalid: 'default or predicate value fails its column schema',
    mergeTree: 'MergeTree options require ClickHouse',
    reference: 'ClickHouse does not support foreign keys',
    unique: 'ClickHouse does not support unique, partial, or GiST indexes',
    fulltext: 'engine does not support full-text search',
    collection: 'ClickHouse collection column accepts no Nullable, default, or JSON path expression',
    mergeTreeColumn: 'mergeTree expires requires an instant column, version an integer or instant, and codecs a stored column',
    mergeTreeExpires: 'mergeTree expires requires a finite positive duration',
    duplicateTable: 'catalog declares table name more than once',
    duplicateColumn: 'table declares column name more than once after naming transform',
    duplicateIndex: 'table declares index identifier more than once',
    referenceArity: 'reference column count differs from target key',
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Reason = Schema.TaggedUnion({ Unsupported: { refusal: Schema.Literals(Struct.keys(refusals)) }, Required: {}, Retype: {}, RetainedReference: { target: Schema.String } });

// --- [ERRORS] --------------------------------------------------------------------------

class ReconciliationError extends Schema.TaggedError<ReconciliationError, { readonly brand: unique symbol }>()('ReconciliationError', {
    findings: Schema.NonEmptyArray(Schema.Struct({ table: Schema.String, columns: Schema.NonEmptyArray(Schema.String), reason: Reason })),
    message: Schema.String,
}) {
    static readonly unsupported = (table: string, refusal: keyof typeof refusals, columns: readonly string[]) => ReconciliationError.#finding(table, columns, { _tag: 'Unsupported', refusal });
    static readonly required = (table: string, columns: readonly string[]) => ReconciliationError.#finding(table, columns, { _tag: 'Required' });
    static readonly retype = (table: string, columns: readonly string[]) => ReconciliationError.#finding(table, columns, { _tag: 'Retype' });
    static readonly retainedReference = (table: string, columns: readonly string[], target: string) => ReconciliationError.#finding(table, columns, { _tag: 'RetainedReference', target });
    static readonly raise = (findings: readonly ReconciliationError['findings'][number][]): Effect.Effect<void, ReconciliationError> =>
        Option.liftPredicate(findings, Array.isReadonlyArrayNonEmpty).pipe(
            Option.map((nonEmpty) => Effect.fail(ReconciliationError.make({ findings: nonEmpty, message: nonEmpty.map(({ table, columns, reason }) => `${table} (${columns.join(', ')}) ${ReconciliationError.#describe(reason)}`).join('\n') }))),
            Effect.transposeOption,
            Effect.asVoid,
        );
    static readonly #describe = Reason.match({
        Unsupported: ({ refusal }) => refusals[refusal],
        Required: () => 'required column needs a default for existing rows',
        Retype: () => 'stored definition differs; declare retype',
        RetainedReference: ({ target }) => `references dropped table ${target}`,
    });
    static readonly #finding = (table: string, columns: readonly string[], reason: ReconciliationError['findings'][number]['reason']): readonly ReconciliationError['findings'][number][] => Array.match(columns, { onEmpty: Array.empty, onNonEmpty: (nonEmpty) => [{ table, columns: Array.dedupe(nonEmpty), reason }] });

    override readonly [ErrorReporter.severity] = 'Error';
    override get [ErrorReporter.attributes]() {
        return { findings: this.findings.length, tables: Array.dedupe(this.findings.map(Struct.get('table'))) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReconciliationError };
