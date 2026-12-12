import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class ColorError extends ReasonError.tagged<ColorError>()('ColorError', {
    Parse: {},
    Profile: {},
    Transform: {},
    Range: { expected: Schema.Int, received: Schema.Int },
    Domain: {},
    Unsolved: { residual: Schema.Finite },
    Codec: {},
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return ColorError.fields.reason.isAnyOf(['Profile', 'Transform'])(this.reason) ? ('Warn' as const) : ('Info' as const);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorError };
