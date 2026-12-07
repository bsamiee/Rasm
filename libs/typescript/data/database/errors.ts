import { Array, Effect, ErrorReporter, Option, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Reason = Schema.TaggedUnion({
    Unsupported: {
        refusal: Schema.Literals([
            'unbounded',
            'mixed',
            'reserved',
            'generatedKey',
            'tenant',
            'search',
            'casefold',
            'opclass',
            'generated',
            'retained',
            'invalid',
            'mergeTree',
            'reference',
            'unique',
            'fulltext',
            'collection',
            'mergeTreeColumn',
            'mergeTreeExpires',
            'duplicateTable',
            'duplicateColumn',
            'duplicateIndex',
            'referenceArity',
        ]),
    },
    Required: {},
    Retype: {},
    RetainedReference: { target: Schema.String },
});

// --- [ERRORS] --------------------------------------------------------------------------

class ReconciliationError extends Schema.TaggedError<ReconciliationError, { readonly brand: unique symbol }>()('ReconciliationError', {
    findings: Schema.NonEmptyArray(Schema.Struct({ table: Schema.String, columns: Schema.NonEmptyArray(Schema.String), reason: Reason })),
    message: Schema.String,
}) {
    static readonly finding = (table: string, columns: readonly string[], reason: ReconciliationError['findings'][number]['reason']): readonly ReconciliationError['findings'][number][] => Array.match(columns, { onEmpty: Array.empty, onNonEmpty: (nonEmpty) => [{ table, columns: Array.dedupe(nonEmpty), reason }] });
    static readonly unsupported = (table: string, refusal: (typeof Reason.cases.Unsupported.Type)['refusal'], columns: readonly string[]) => ReconciliationError.finding(table, columns, { _tag: 'Unsupported', refusal });
    static readonly raise = (findings: readonly ReconciliationError['findings'][number][]): Effect.Effect<void, ReconciliationError> =>
        Option.liftPredicate(findings, Array.isReadonlyArrayNonEmpty).pipe(
            Option.map((nonEmpty) => Effect.fail(ReconciliationError.make({ findings: nonEmpty, message: nonEmpty.map(({ table, columns, reason }) => [`${table} (${columns.join(', ')})`, ...Record.values<string, string>(reason)].join(' ')).join('\n') }))),
            Effect.transposeOption,
            Effect.asVoid,
        );

    override readonly [ErrorReporter.severity] = 'Error';
    override get [ErrorReporter.attributes]() {
        return { findings: this.findings.length, tables: Array.dedupe(this.findings.map(Struct.get('table'))) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReconciliationError };
