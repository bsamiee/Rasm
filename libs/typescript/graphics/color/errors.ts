import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class ColorError extends Schema.TaggedError<ColorError, { readonly brand: unique symbol }>()(
    'ColorError',
    ReasonError.fields({
        Parse: {},
        Profile: {},
        Transform: {},
        Range: { expected: Schema.Int, received: Schema.Int },
        Domain: {},
        Unsolved: { residual: Schema.Finite },
        Codec: {},
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ColorError['reason'], subject: string, cause?: unknown) => ColorError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: ColorError['reason'], subject: string) => (cause?: unknown) => ColorError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return ColorError.fields.reason.isAnyOf(['Profile', 'Transform'])(this.reason) ? ('Warn' as const) : ('Info' as const);
    }

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorError };
