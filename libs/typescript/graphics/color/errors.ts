import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class ColorError extends ReasonError.tagged<ColorError>()(
    'ColorError',
    { Parse: {}, Profile: {}, Transform: {}, Range: { expected: Schema.Int, received: Schema.Int }, Domain: {}, Unsolved: { residual: Schema.Finite }, Codec: {} },
    { severity: { Parse: 'Info', Profile: 'Warn', Transform: 'Warn', Range: 'Info', Domain: 'Info', Unsolved: 'Info', Codec: 'Info' } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorError };
