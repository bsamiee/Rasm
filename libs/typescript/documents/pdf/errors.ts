import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';
import { Standard } from '#/conformance/standard';

// --- [ERRORS] --------------------------------------------------------------------------

class PdfError extends ReasonError.tagged<PdfError>()('PdfError', {
    Malformed: {},
    Missing: {},
    Unavailable: {},
    PasswordRequired: {},
    PasswordRejected: {},
    Unsupported: { engine: Schema.NonEmptyString },
    Nonconforming: { engine: Schema.NonEmptyString, suggested: Schema.optionalKey(Standard) },
    Engine: { engine: Schema.NonEmptyString },
    Exit: { engine: Schema.NonEmptyString, code: Schema.Int },
}) {
    // --- [FORMATTING]

    static readonly #isStandard = Schema.is(Standard);

    static override describe(value: unknown) {
        return PdfError.#isStandard(value) ? Standard.designation(value) : undefined;
    }

    // --- [REPORTING]

    static readonly #severity = { Malformed: 'Warn', Missing: 'Warn', Unavailable: 'Warn', PasswordRequired: 'Info', PasswordRejected: 'Info', Unsupported: 'Warn', Nonconforming: 'Info', Engine: 'Error', Exit: 'Error' } as const satisfies Record<PdfError['reason']['_tag'], LogLevel.Severity>;

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return PdfError.#severity[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfError };
