import { ErrorReporter, type LogLevel, Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Engine = Schema.Literals(['mupdf', 'pdfnative', 'kura-pdf', 'kura-pdf-wasm', 'page-validation-wasm', 'ghostscript', 'printing-services']);

// --- [ERRORS] --------------------------------------------------------------------------

class PdfError extends Schema.TaggedError<PdfError, { readonly brand: unique symbol }>()('PdfError', {
    reason: Schema.TaggedUnion({
        Malformed: {},
        PasswordRequired: {},
        PasswordRejected: {},
        Engine: { engine: Engine },
        Exit: { engine: Engine, code: Schema.Int },
    }),
    operation: Schema.NonEmptyString,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly Engine = Engine;

    static readonly of =
        (reason: PdfError['reason'], operation: string) =>
        (cause?: unknown): PdfError =>
            PdfError.make({ reason, operation, ...(cause === undefined ? {} : { cause }), message: [operation, ...Record.values<string, string | number>(reason)].join(' ') });

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }

    override get [ErrorReporter.attributes]() {
        return { operation: this.operation, reason: this.reason._tag };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const SEVERITY = {
    Malformed: 'Warn',
    PasswordRequired: 'Info',
    PasswordRejected: 'Info',
    Engine: 'Error',
    Exit: 'Error',
} as const satisfies Record<PdfError['reason']['_tag'], LogLevel.Severity>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfError };
