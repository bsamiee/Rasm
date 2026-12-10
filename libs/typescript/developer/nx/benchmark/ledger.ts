import { dirname } from 'node:path';
import { Array, Effect, FileSystem, Schema, Stream, String, Struct } from 'effect';
import { Csv, Ndjson } from 'effect/encoding';
import { NxError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sanitizeCell = (value: string): string => value.replaceAll(/[\t\r\n]+/gu, ' ').trim();

// --- [MODELS] --------------------------------------------------------------------------

const DecisionKind = Schema.Literals(['keep', 'revert', 'baseline', 'superseded', 'reject']);
const EvalOutcome = Schema.Literals(['accepted', 'rejected', 'reverted', 'baseline']);

class DecisionRow extends Schema.Class<DecisionRow, { readonly brand: unique symbol }>('DecisionRow')({
    timestamp: Schema.NonEmptyString,
    commit: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    benchmark: Schema.NonEmptyString,
    metric: Schema.NonEmptyString,
    baseline: Schema.Finite,
    candidate: Schema.Finite,
    delta_pct: Schema.Finite,
    p_value: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    decision: DecisionKind,
    variable: Schema.String,
    notes: Schema.String,
}) {
    static readonly columns = Struct.keys(DecisionRow.fields);
    static readonly header = DecisionRow.columns.join('\t');

    static readonly parseTsv = Effect.fnUntraced(function* (text: string, subject: string) {
        const trimmed = text.trim();
        if (String.isEmpty(trimmed)) {
            return Array.empty<DecisionRow>();
        }
        const firstLine = trimmed.split(/\r?\n/u, 1)[0] ?? '';
        if (firstLine !== DecisionRow.header) {
            return yield* NxError.of({ _tag: 'Mismatch', field: 'header', expected: DecisionRow.header, actual: firstLine }, subject);
        }
        return yield* Stream.make(text).pipe(
            Stream.pipeThroughChannel(Csv.decodeSchemaString(DecisionRow)({ delimiter: '\t', headers: true, ignoreEmptyLines: true })),
            Stream.runCollect,
            Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)),
        );
    });

    static readonly formatTsv = (rows: readonly DecisionRow[], headers = false) =>
        Stream.fromIterable(
            rows.map(
                (row) =>
                    new DecisionRow({
                        ...row,
                        timestamp: sanitizeCell(row.timestamp),
                        commit: sanitizeCell(row.commit),
                        suite: sanitizeCell(row.suite),
                        benchmark: sanitizeCell(row.benchmark),
                        metric: sanitizeCell(row.metric),
                        variable: sanitizeCell(row.variable),
                        notes: sanitizeCell(row.notes),
                    }),
            ),
        ).pipe(
            Stream.pipeThroughChannel(Csv.encodeSchemaString(DecisionRow)({ delimiter: '\t', newline: '\n', headers })),
            Stream.mkString,
            Effect.mapError(NxError.from({ _tag: 'Undecodable' }, 'decision.tsv')),
        );

    static readonly read = Effect.fnUntraced(function* (filePath: string) {
        const fs = yield* FileSystem.FileSystem;
        const text = yield* fs.readFileString(filePath).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
        return yield* DecisionRow.parseTsv(text, filePath);
    });

    static readonly append = Effect.fnUntraced(function* (filePath: string, rows: readonly DecisionRow[]) {
        const fs = yield* FileSystem.FileSystem;
        yield* fs.makeDirectory(dirname(filePath), { recursive: true });
        const existing = yield* fs.readFileString(filePath).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
        const needsHeader = String.isEmpty(existing.trim());
        const encoded = yield* DecisionRow.formatTsv(rows, needsHeader);
        const prefix = !needsHeader && String.isNonEmpty(encoded) && !existing.endsWith('\n') ? '\n' : '';
        yield* Effect.when(fs.writeFileString(filePath, `${prefix}${encoded}`, { flag: 'a' }), Effect.succeed(String.isNonEmpty(encoded)));
    });
}

class EvalMetric extends Schema.Opaque<EvalMetric>()(
    Schema.Struct({
        baseline: Schema.Finite,
        candidate: Schema.Finite,
        deltaPct: Schema.Finite,
        pValue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    }),
) {}

class EvalEntry extends Schema.Class<EvalEntry, { readonly brand: unique symbol }>('EvalEntry')({
    timestamp: Schema.NonEmptyString,
    commit: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    outcome: EvalOutcome,
    metrics: Schema.Record(Schema.String, EvalMetric),
    kendallTau: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1 }))),
    notes: Schema.optionalKey(Schema.String),
}) {
    static readonly parseJsonl = (text: string, subject = 'EVAL_LEDGER.jsonl') =>
        Stream.make(text).pipe(
            Stream.pipeThroughChannel(Ndjson.decodeSchemaString(EvalEntry)({ ignoreEmptyLines: true })),
            Stream.runCollect,
            Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)),
        );

    static readonly formatJsonl = (entries: readonly EvalEntry[]) =>
        Stream.fromIterable(entries).pipe(
            Stream.pipeThroughChannel(Ndjson.encodeSchemaString(EvalEntry)()),
            Stream.mkString,
            Effect.mapError(NxError.from({ _tag: 'Undecodable' }, 'EVAL_LEDGER.jsonl')),
        );

    static readonly read = Effect.fnUntraced(function* (filePath: string) {
        const fs = yield* FileSystem.FileSystem;
        const text = yield* fs.readFileString(filePath).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
        return yield* EvalEntry.parseJsonl(text, filePath);
    });

    static readonly append = Effect.fnUntraced(function* (filePath: string, entry: EvalEntry) {
        const fs = yield* FileSystem.FileSystem;
        yield* fs.makeDirectory(dirname(filePath), { recursive: true });
        yield* fs.writeFileString(filePath, yield* EvalEntry.formatJsonl([entry]), { flag: 'a' });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DecisionRow, EvalEntry, EvalMetric };
