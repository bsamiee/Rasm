import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSALS = ['Value', 'Position', 'Delimiter', 'Braces'] as const;

// --- [ERRORS] --------------------------------------------------------------------------

class ShellError extends Schema.TaggedError<ShellError, { readonly brand: unique symbol }>()(
    'ShellError',
    ReasonError.fields({
        Syntax: { offset: Schema.Option(Schema.Int), incomplete: Schema.Boolean },
        Dialect: {},
        Construction: { hole: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Escape']) },
        Edit: { offset: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Overlap']) },
        Host: {},
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ShellError['reason'], subject: string, cause?: unknown) => ShellError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: ShellError['reason'], subject: string) => (cause?: unknown) => ShellError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return ShellError.fields.reason.guards.Host(this.reason) ? ('Warn' as const) : ('Info' as const);
    }

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShellError };
