import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';
import { Standard } from '#/conformance/standard';

// --- [ERRORS] --------------------------------------------------------------------------

class PdfError extends Schema.TaggedError<PdfError, { readonly brand: unique symbol }>()(
    'PdfError',
    ReasonError.fields({
        Malformed: {},
        Missing: {},
        Unavailable: {},
        PasswordRequired: {},
        PasswordRejected: {},
        Unsupported: { engine: Schema.NonEmptyString },
        Nonconforming: { engine: Schema.NonEmptyString, suggested: Schema.optionalKey(Standard) },
        Engine: { engine: Schema.NonEmptyString },
        Exit: { engine: Schema.NonEmptyString, code: Schema.Int },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: PdfError['reason'], subject: string, cause?: unknown) => PdfError.make(ReasonError.input(reason, subject, cause, (value) => (Schema.is(Standard)(value) ? Standard.designation(value) : undefined)));

    static readonly from = (reason: PdfError['reason'], subject: string) => (cause?: unknown) => PdfError.of(reason, subject, cause);

    // --- [REPORTING]

    static readonly #severity = { Malformed: 'Warn', Missing: 'Warn', Unavailable: 'Warn', PasswordRequired: 'Info', PasswordRejected: 'Info', Unsupported: 'Warn', Nonconforming: 'Info', Engine: 'Error', Exit: 'Error' } as const satisfies Record<PdfError['reason']['_tag'], LogLevel.Severity>;

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return PdfError.#severity[this.reason._tag];
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfError };
