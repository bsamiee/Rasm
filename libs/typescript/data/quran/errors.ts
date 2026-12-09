import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class QuranError extends Schema.TaggedError<QuranError, { readonly brand: unique symbol }>()(
    'QuranError',
    ReasonError.fields({
        Unreadable: {},
        Mismatched: { expected: Schema.String, actual: Schema.String },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: QuranError['reason'], subject: string, cause?: unknown) => QuranError.make(ReasonError.input(reason, subject, cause));
    static readonly from = (reason: QuranError['reason'], subject: string) => (cause?: unknown) => QuranError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return this.reason._tag === 'Unreadable' ? ('Warn' as const) : ('Info' as const);
    }

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { QuranError };
