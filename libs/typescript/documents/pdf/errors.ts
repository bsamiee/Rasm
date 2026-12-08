import { ErrorReporter, type LogLevel, Record, Schema, String } from 'effect';
import { Standard } from '#/conformance/standard';

// --- [MODELS] --------------------------------------------------------------------------

const Engine = Schema.Literals(['mupdf', 'pdfjs', 'kura', 'ghostscript', 'libpdf', 'pkijs', 'page-validation', 'pdfnative', 'printing-services', 'qpdf', 'pixelmatch', 'chromium', 'gotenberg', 'typst', 'paddle', 'vision']);

// --- [ERRORS] --------------------------------------------------------------------------

class PdfError extends Schema.TaggedError<PdfError, { readonly brand: unique symbol }>()('PdfError', {
    reason: Schema.TaggedUnion({
        Malformed: {},
        Missing: {},
        Unavailable: {},
        PasswordRequired: {},
        PasswordRejected: {},
        Unsupported: { engine: Engine },
        Nonconforming: { engine: Engine, suggested: Schema.optionalKey(Standard) },
        Engine: { engine: Engine },
        Exit: { engine: Engine, code: Schema.Int },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly Engine = Engine;

    static readonly of =
        (reason: PdfError['reason'], subject: string) =>
        (cause?: unknown): PdfError => {
            const { _tag, ...fields } = reason;
            return PdfError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.toLowerCase(_tag), ...Record.values<string, string | number>(fields)].join(' ') });
        };

    // --- [REPORTING]

    static readonly #severity = { Malformed: 'Warn', Missing: 'Warn', Unavailable: 'Warn', PasswordRequired: 'Info', PasswordRejected: 'Info', Unsupported: 'Warn', Nonconforming: 'Info', Engine: 'Error', Exit: 'Error' } as const satisfies Record<PdfError['reason']['_tag'], LogLevel.Severity>;

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return PdfError.#severity[this.reason._tag];
    }

    override get [ErrorReporter.attributes]() {
        const { _tag, ...fields } = this.reason;
        return { subject: this.subject, reason: _tag, ...fields };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfError };
