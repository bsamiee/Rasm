import { ReasonError } from '@rasm/errors/reason';
import { Duration, Exit, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REFUSALS = ['Value', 'Position', 'Delimiter', 'Braces'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

class ShellError extends ReasonError.tagged<ShellError>()(
    'ShellError',
    { Syntax: { offset: Schema.Option(Schema.Int), incomplete: Schema.Boolean }, Dialect: {}, Interpolation: { expression: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Escape']) }, Edit: { offset: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Overlap']) }, Unavailable: {} },
    { severity: { Syntax: 'Info', Dialect: 'Info', Interpolation: 'Info', Edit: 'Info', Unavailable: 'Warn' } },
) {
    static readonly timeToLive = <A>(exit: Exit.Exit<A, ShellError>): Duration.Duration => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShellError };
