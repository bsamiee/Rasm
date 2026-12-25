import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REFUSALS = ['Value', 'Position', 'Delimiter', 'Braces'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

class ShellError extends ReasonError.tagged<ShellError>()(
    'ShellError',
    { Syntax: { offset: Schema.Option(Schema.Int), incomplete: Schema.Boolean }, Dialect: {}, Construction: { hole: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Escape']) }, Edit: { offset: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Overlap']) }, Host: {} },
    { severity: { Syntax: 'Info', Dialect: 'Info', Construction: 'Info', Edit: 'Info', Host: 'Warn' } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShellError };
