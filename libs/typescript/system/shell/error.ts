import { ErrorReporter, type LogLevel, Option, Schema, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const refusals = ['Value', 'Position', 'Delimiter', 'Braces'] as const;

// --- [ERRORS] --------------------------------------------------------------------------

class ShellError extends Schema.TaggedError<ShellError, { readonly brand: unique symbol }>()('ShellError', {
    reason: Schema.TaggedUnion({
        Syntax: { offset: Schema.Option(Schema.Int), incomplete: Schema.Boolean },
        Dialect: {},
        Construction: { hole: Schema.Int, kind: Schema.Literals([...refusals, 'Escape']) },
        Edit: { offset: Schema.Int, kind: Schema.Literals([...refusals, 'Overlap']) },
        Host: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: ShellError['reason'], subject: string) => (cause?: unknown) =>
        ShellError.make({
            reason,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [
                subject,
                String.toLowerCase(reason._tag),
                ...ShellError.fields.reason.matchOrElse(
                    reason,
                    {
                        Syntax: ({ offset, incomplete }) => [...(incomplete ? ['incomplete'] : []), ...Option.toArray(Option.map(offset, (at) => `offset ${at}`))],
                        Construction: ({ hole, kind }) => [String.toLowerCase(kind), `hole ${hole}`],
                        Edit: ({ offset, kind }) => [String.toLowerCase(kind), `offset ${offset}`],
                    },
                    () => [],
                ),
            ].join(' '),
        });

    override readonly [ErrorReporter.severity]: LogLevel.Severity = ShellError.fields.reason.guards.Host(this.reason) ? 'Warn' : 'Info';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShellError };
