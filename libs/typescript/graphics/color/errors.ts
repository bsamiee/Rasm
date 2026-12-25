import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

const Closest = Schema.suspend((): typeof Color => Color);

const isColor = Schema.is(Closest);

class ColorError extends ReasonError.tagged<ColorError>()(
    'ColorError',
    { Parse: {}, Profile: {}, Transform: {}, Range: { expected: Schema.Int, received: Schema.Int }, Domain: {}, Unsolved: { measure: Schema.String, required: Schema.Finite, reached: Schema.Finite }, Codec: {} },
    { severity: { Parse: 'Info', Profile: 'Warn', Transform: 'Warn', Range: 'Info', Domain: 'Info', Unsolved: 'Info', Codec: 'Info' }, describe: (value) => (isColor(value) ? value.toCss() : undefined), fields: { closest: Schema.optionalKey(Closest) } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorError };
