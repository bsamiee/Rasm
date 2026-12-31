import { ReasonError } from '@rasm/errors/reason';
import { Array, Effect, ErrorReporter, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Finding = Schema.Struct({
    table: Schema.String,
    columns: Schema.NonEmptyArray(Schema.String),
    option: Schema.Literals(['tables', 'retired', 'fields', 'defaults', 'generated', 'indexes', 'references', 'fulltext', 'tenant', 'mergeTree', 'retype']),
    target: Schema.optionalKey(Schema.String),
    detail: Schema.String,
});

class DatabaseError extends ReasonError.tagged<DatabaseError>()(
    'DatabaseError',
    { Unsupported: { findings: Schema.NonEmptyArray(Finding) }, Conflicting: { findings: Schema.NonEmptyArray(Finding) } },
    { describe: (value) => (isFinding(value) ? `${value.table} (${value.columns.join(', ')}) ${value.option} ${value.detail}` : undefined) },
) {
    static readonly Finding = Finding;

    static readonly refuse = (reason: DatabaseError['reason']['_tag'], subject: string, entries: readonly (Omit<typeof Finding.Type, 'columns'> & { readonly columns: readonly string[] })[]): Effect.Effect<void, DatabaseError> =>
        Array.match(
            entries.flatMap(({ columns, ...finding }) => Array.match(Array.dedupe(columns), { onEmpty: Array.empty, onNonEmpty: (columnNames) => [{ ...finding, columns: columnNames }] })),
            { onEmpty: () => Effect.void, onNonEmpty: (findings) => DatabaseError.of({ _tag: reason, findings }, subject) },
        );

    override get [ErrorReporter.attributes]() {
        return { ...super[ErrorReporter.attributes], tables: Array.dedupe(this.reason.findings.map(Struct.get('table'))) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFinding = Schema.is(Finding);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DatabaseError };
