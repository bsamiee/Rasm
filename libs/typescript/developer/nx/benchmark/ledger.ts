import { dirname } from 'node:path';
import { Array, Boolean, Effect, FileSystem, Number, Result, Schema, String } from 'effect';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECISION_COLUMNS = ['timestamp', 'commit', 'suite', 'benchmark', 'metric', 'baseline', 'candidate', 'delta_pct', 'p_value', 'decision', 'variable', 'notes'] as const;
const DECISION_HEADER = DECISION_COLUMNS.join('\t');
const MIN_KENDALL_TAU = 0.5;

// --- [MODELS] --------------------------------------------------------------------------

const DecisionKind = Schema.Literals(['keep', 'revert', 'baseline', 'superseded', 'reject']);

class DecisionRow extends Schema.Opaque<DecisionRow>()(
    Schema.Struct({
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
    }),
) {}

const EvalOutcome = Schema.Literals(['accepted', 'rejected', 'reverted', 'baseline']);

class EvalMetricSummary extends Schema.Opaque<EvalMetricSummary>()(
    Schema.Struct({
        baseline: Schema.Finite,
        candidate: Schema.Finite,
        deltaPct: Schema.Finite,
        pValue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    }),
) {}

class EvalEntry extends Schema.Opaque<EvalEntry>()(
    Schema.Struct({
        timestamp: Schema.NonEmptyString,
        commit: Schema.NonEmptyString,
        suite: Schema.NonEmptyString,
        outcome: EvalOutcome,
        metrics: Schema.Record(Schema.String, EvalMetricSummary),
        kendallTau: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1 }))),
        notes: Schema.optionalKey(Schema.String),
    }),
) {}

const EvalEntryJson = Schema.fromJsonString(EvalEntry);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TSV_CODEC]

const sanitizeCell = (value: string): string => value.replaceAll(/[\t\r\n]+/gu, ' ').trim();

const formatDecisionRow = (row: DecisionRow): string =>
    [
        sanitizeCell(row.timestamp),
        sanitizeCell(row.commit),
        sanitizeCell(row.suite),
        sanitizeCell(row.benchmark),
        sanitizeCell(row.metric),
        `${row.baseline}`,
        `${row.candidate}`,
        `${row.delta_pct}`,
        `${row.p_value}`,
        row.decision,
        sanitizeCell(row.variable),
        sanitizeCell(row.notes),
    ].join('\t');

const parseDecisionTsv = (text: string, subject = 'decision.tsv'): Result.Result<readonly DecisionRow[], NxError> => {
    const lines = text
        .split(/\r?\n/u)
        .map((line) => line.trimEnd())
        .filter(String.isNonEmpty);
    return Array.matchLeft(lines, {
        onEmpty: () => Result.succeed([]),
        onNonEmpty: (header, rest) =>
            Boolean.match(header === DECISION_HEADER, {
                onFalse: () => Result.fail(NxError.of({ _tag: 'Mismatch', field: 'header', expected: DECISION_HEADER, actual: header }, subject)),
                onTrue: () =>
                    Result.all(
                        rest.map((line, index) => {
                            const lineNumber = index + 2;
                            const cells = line.split('\t');
                            return Boolean.match(cells.length === DECISION_COLUMNS.length, {
                                onFalse: () => Result.fail(NxError.of({ _tag: 'Undecodable', files: [subject] }, `${subject}:${lineNumber} has ${cells.length} columns, expected ${DECISION_COLUMNS.length}`)),
                                onTrue: () =>
                                    Schema.decodeUnknownResult(DecisionRow)({
                                        timestamp: cells[0],
                                        commit: cells[1],
                                        suite: cells[2],
                                        benchmark: cells[3],
                                        metric: cells[4],
                                        baseline: globalThis.Number(cells[5]),
                                        candidate: globalThis.Number(cells[6]),
                                        delta_pct: globalThis.Number(cells[7]),
                                        p_value: globalThis.Number(cells[8]),
                                        decision: cells[9],
                                        variable: cells[10] ?? '',
                                        notes: cells[11] ?? '',
                                    }).pipe(Result.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, `${subject}:${lineNumber}`))),
                            });
                        }),
                    ),
            }),
    });
};

// --- [JSONL_CODEC]

const formatEvalEntry = (entry: EvalEntry): string => Schema.encodeSync(EvalEntryJson)(entry);

const parseEvalJsonl = (text: string, subject = 'EVAL_LEDGER.jsonl'): Result.Result<readonly EvalEntry[], NxError> => {
    const lines = text
        .split(/\r?\n/u)
        .map((line) => line.trim())
        .filter(String.isNonEmpty);
    return Result.all(lines.map((line, index) => Schema.decodeResult(EvalEntryJson)(line).pipe(Result.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, `${subject}:${index + 1}`)))));
};

// --- [LEDGER_IO]

const appendDecisions = Effect.fnUntraced(function* (filePath: string, rows: readonly DecisionRow[]) {
    const fs = yield* FileSystem.FileSystem;
    yield* fs.makeDirectory(dirname(filePath), { recursive: true });
    const existing = yield* fs.readFileString(filePath).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
    const needsHeader = String.isEmpty(existing.trim());
    const prefix = Boolean.match(needsHeader, {
        onTrue: () => `${DECISION_HEADER}\n`,
        onFalse: () => (existing.endsWith('\n') ? '' : '\n'),
    });
    const payload = Array.match(rows, {
        onEmpty: () => (needsHeader ? `${DECISION_HEADER}\n` : ''),
        onNonEmpty: (items) => `${prefix}${items.map(formatDecisionRow).join('\n')}\n`,
    });
    yield* Effect.when(fs.writeFileString(filePath, payload, { flag: 'a' }), Effect.succeed(String.isNonEmpty(payload)));
});

const readDecisions = Effect.fnUntraced(function* (filePath: string) {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* fs.readFileString(filePath).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
    return yield* Effect.fromResult(parseDecisionTsv(text, filePath));
});

const appendEval = Effect.fnUntraced(function* (filePath: string, entry: EvalEntry) {
    const fs = yield* FileSystem.FileSystem;
    yield* fs.makeDirectory(dirname(filePath), { recursive: true });
    yield* fs.writeFileString(filePath, `${formatEvalEntry(entry)}\n`, { flag: 'a' });
});

const readEvals = Effect.fnUntraced(function* (filePath: string) {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* fs.readFileString(filePath).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
    return yield* Effect.fromResult(parseEvalJsonl(text, filePath));
});

// --- [RANK_CORRELATION]

const kendallTau = (
    pairs: readonly (readonly [proxy: number, canonical: number])[],
    options?: {
        readonly minDeltaProxy?: number;
        readonly minDeltaCanonical?: number;
        readonly threshold?: number;
    },
) => {
    const minDeltaProxy = options?.minDeltaProxy ?? 0;
    const minDeltaCanonical = options?.minDeltaCanonical ?? 0;
    const threshold = options?.threshold ?? MIN_KENDALL_TAU;
    const comparisons = pairs.flatMap(([px, cx], i) =>
        pairs.slice(i + 1).flatMap(([py, cy]) => {
            const dx = px - py;
            const dy = cx - cy;
            return Math.abs(dx) < minDeltaProxy && Math.abs(dy) < minDeltaCanonical ? [] : [{ sx: Math.abs(dx) < minDeltaProxy ? 0 : Math.sign(dx), sy: Math.abs(dy) < minDeltaCanonical ? 0 : Math.sign(dy) }];
        }),
    );
    const evaluated = comparisons.length;
    const concordant = comparisons.filter(({ sx, sy }) => sx * sy > 0).length;
    const discordant = comparisons.filter(({ sx, sy }) => sx * sy < 0).length;
    const tiesProxy = comparisons.filter(({ sx }) => sx === 0).length;
    const tiesCanonical = comparisons.filter(({ sy }) => sy === 0).length;
    const denominator = Math.sqrt((evaluated - tiesProxy) * (evaluated - tiesCanonical));
    const tau = Boolean.match(denominator > 0, {
        onTrue: () => Number.clamp((concordant - discordant) / denominator, { minimum: -1, maximum: 1 }),
        onFalse: () => 0,
    });
    return {
        tau,
        concordant,
        discordant,
        tiesProxy,
        tiesCanonical,
        pairs: evaluated,
        valid: evaluated > 0 && tau >= threshold,
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ledger = {
    DECISION_COLUMNS,
    DECISION_HEADER,
    MIN_KENDALL_TAU,
    DecisionKind,
    DecisionRow,
    EvalOutcome,
    EvalMetricSummary,
    EvalEntry,
    EvalEntryJson,
    formatDecisionRow,
    parseDecisionTsv,
    formatEvalEntry,
    parseEvalJsonl,
    appendDecisions,
    readDecisions,
    appendEval,
    readEvals,
    kendallTau,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ledger };
