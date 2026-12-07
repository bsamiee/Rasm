import { Boolean, Effect, ErrorReporter, type LogLevel, Match, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Detail = Schema.optionalKey(Schema.NonEmptyString);

const Engine = Schema.Literals(['mupdf', 'kura-pdf', 'kura-pdf-wasm', 'pdfnative', 'page-validation-wasm', 'ghostscript', 'papersizes-guide', 'printing-services']);

const Reason = Schema.TaggedUnion({
    Malformed: { detail: Detail },
    Encrypted: { detail: Detail },
    PageOutOfRange: { page: Schema.Int, pageCount: Schema.Int },
    Geometry: { detail: Detail },
    Preflight: { engine: Engine, detail: Detail },
    Conversion: { engine: Engine, level: Schema.String, detail: Detail },
    Separation: { exitCode: Schema.Int, detail: Detail },
    Engine: { engine: Engine, detail: Detail },
    Unsupported: { detail: Detail },
});

// --- [ERRORS] --------------------------------------------------------------------------

class PdfError extends Schema.TaggedError<PdfError, { readonly brand: unique symbol }>()('PdfError', {
    reason: Reason,
    operation: Schema.NonEmptyString,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [SCHEMAS]

    static readonly Engine = Engine;
    static readonly Reason = Reason;

    // --- [CONSTRUCTORS]

    static readonly of =
        (reason: PdfError['reason'], operation: string) =>
        (cause?: unknown): PdfError =>
            PdfError.make({
                reason,
                operation,
                ...Option.match(Option.fromUndefinedOr(cause), {
                    onNone: () => ({}),
                    onSome: (defect) => ({ cause: defect }),
                }),
                message: formatMessage(operation, reason),
            });

    static readonly ensure = (condition: boolean, reason: PdfError['reason'], operation: string): Effect.Effect<void, PdfError> =>
        Boolean.match(condition, {
            onTrue: () => Effect.void,
            onFalse: () => Effect.fail(PdfError.of(reason, operation)()),
        });

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return Match.value(this.reason).pipe(
            Match.tagsExhaustive({
                Malformed: () => 'Warn' as const,
                Encrypted: () => 'Info' as const,
                PageOutOfRange: () => 'Info' as const,
                Geometry: () => 'Info' as const,
                Preflight: () => 'Warn' as const,
                Conversion: () => 'Error' as const,
                Separation: () => 'Error' as const,
                Engine: () => 'Error' as const,
                Unsupported: () => 'Info' as const,
            }),
        );
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return {
            operation: this.operation,
            reason: this.reason._tag,
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatMessage = (operation: string, reason: PdfError['reason']): string => [operation.trim(), String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].filter(Predicate.and(Predicate.isString, String.isNonEmpty)).join(' ');

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfError };
