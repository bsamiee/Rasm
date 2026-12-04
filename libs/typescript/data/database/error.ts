import { Array, type Data, Effect, ErrorReporter, type LogLevel, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const refusals = {
    unbounded: 'Schema.Number without isFinite stores differently per engine',
    mixed: 'union mixes encoded kinds one column type cannot store',
    reserved: 'names a SQLite rowid alias',
    generatedKey: 'generated column unsupported in key or reference',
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
    collection: 'ClickHouse collection column takes no Nullable, default, or JSON path expression',
    mergeTreeColumn: 'mergeTree expires takes an instant column, version an integer or instant, codecs a stored one',
    mergeTreeExpires: 'mergeTree expires needs finite positive duration',
    duplicateTable: 'catalog declares table name more than once',
    duplicateColumn: 'table declares column name more than once after naming transform',
    duplicateIndex: 'table declares index identifier more than once',
    referenceArity: 'reference column count differs from target key',
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Reason = Schema.TaggedUnion({ Unsupported: { refusal: Schema.Literals(Struct.keys(refusals)) }, Required: {}, Retype: {}, RetainedReference: { target: Schema.String } });

// --- [ERRORS] --------------------------------------------------------------------------

class ReconcileError extends Schema.TaggedError<ReconcileError, { readonly brand: unique symbol }>()('ReconcileError', {
    findings: Schema.NonEmptyArray(Schema.Struct({ table: Schema.String, columns: Schema.NonEmptyArray(Schema.String), reason: Reason })),
    message: Schema.String,
}) {
    static readonly #describe = Reason.match({
        Unsupported: ({ refusal }) => refusals[refusal],
        Required: () => 'required, add default for existing rows',
        Retype: () => 'stored definition differs, declare retype',
        RetainedReference: ({ target }) => `references dropped table ${target}`,
    });
    static readonly #finding = (table: string, columns: readonly string[], reason: ReconcileError['findings'][number]['reason']): readonly ReconcileError['findings'][number][] => Array.match(Array.dedupe(columns), { onEmpty: () => [], onNonEmpty: (named) => [{ table, columns: named, reason }] });
    static readonly unsupported = (table: string, refusal: Data.TaggedEnum.Value<ReconcileError['findings'][number]['reason'], 'Unsupported'>['refusal'], columns: readonly string[]): readonly ReconcileError['findings'][number][] => ReconcileError.#finding(table, columns, Reason.cases.Unsupported.make({ refusal }));
    static readonly required = (table: string, columns: readonly string[]): readonly ReconcileError['findings'][number][] => ReconcileError.#finding(table, columns, Reason.cases.Required.make({}));
    static readonly retype = (table: string, columns: readonly string[]): readonly ReconcileError['findings'][number][] => ReconcileError.#finding(table, columns, Reason.cases.Retype.make({}));
    static readonly retainedReference = (table: string, columns: readonly string[], target: string): readonly ReconcileError['findings'][number][] => ReconcileError.#finding(table, columns, Reason.cases.RetainedReference.make({ target }));
    static readonly of = (findings: ReconcileError['findings']): ReconcileError => ReconcileError.make({ findings, message: findings.map(({ table, columns, reason }) => `${table} (${columns.join(', ')}) ${ReconcileError.#describe(reason)}`).join('\n') });
    static readonly raise = (findings: readonly ReconcileError['findings'][number][]): Effect.Effect<void, ReconcileError> => (Array.isReadonlyArrayNonEmpty(findings) ? ReconcileError.of(findings) : Effect.void);
    override get [ErrorReporter.severity](): LogLevel.Severity {
        return 'Error';
    }
    override get [ErrorReporter.attributes](): { readonly findings: number; readonly tables: readonly string[] } {
        return { findings: this.findings.length, tables: Array.dedupe(this.findings.map(Struct.get('table'))) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReconcileError };
