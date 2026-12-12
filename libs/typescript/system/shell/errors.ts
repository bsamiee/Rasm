import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSALS = ['Value', 'Position', 'Delimiter', 'Braces'] as const;

// --- [ERRORS] --------------------------------------------------------------------------

class ShellError extends ReasonError.tagged<ShellError>()('ShellError', {
    Syntax: { offset: Schema.Option(Schema.Int), incomplete: Schema.Boolean },
    Dialect: {},
    Construction: { hole: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Escape']) },
    Edit: { offset: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Overlap']) },
    Host: {},
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return ShellError.fields.reason.guards.Host(this.reason) ? ('Warn' as const) : ('Info' as const);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShellError };
