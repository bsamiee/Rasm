import { ReasonError } from '@rasm/errors/reason';
import { Predicate, Schema } from 'effect';
import type { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

const Closest = Schema.declare((value): value is Color => Predicate.hasProperty(value, 'toCss') && Predicate.isFunction(value.toCss), { expected: 'Color' });

class ColorError extends ReasonError.tagged<ColorError>()(
    'ColorError',
    { Parse: {}, Profile: {}, Transform: {}, Range: { expected: Schema.Int, received: Schema.Int }, Domain: {}, Unsolved: { measure: Schema.String, required: Schema.Finite, reached: Schema.Finite }, Codec: {} },
    { severity: { Parse: 'Info', Profile: 'Warn', Transform: 'Warn', Range: 'Info', Domain: 'Info', Unsolved: 'Info', Codec: 'Info' }, describe: (value) => (isColor(value) ? value.toCss() : undefined), fields: { closest: Schema.optionalKey(Closest) } },
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColor = Schema.is(Closest);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorError };
