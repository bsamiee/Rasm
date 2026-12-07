import { ErrorReporter, type LogLevel, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TuiError extends Schema.TaggedError<TuiError, { readonly brand: unique symbol }>()('TuiError', {
    reason: Schema.TaggedUnion({
        Capability: { capability: Schema.Literals(['tty', 'color', 'interactive']) },
        Launch: {},
        Clipboard: {
            operation: Schema.Literals(['read', 'write', 'clear']),
            status: Schema.Literals(['unsupported', 'failed']),
        },
        DevTools: { server: Schema.optionalKey(Schema.String) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: TuiError['reason'], subject: string) => (cause?: unknown) =>
        TuiError.make({
            reason,
            subject,
            ...(cause === undefined ? undefined : { cause }),
            message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag'])).filter(Predicate.isNotUndefined)].join(' '),
        });
    static readonly capability = (capability: Extract<TuiError['reason'], { readonly _tag: 'Capability' }>['capability'], subject: string) => TuiError.of({ _tag: 'Capability', capability }, subject);
    static readonly launch = (subject: string) => TuiError.of({ _tag: 'Launch' }, subject);
    static readonly clipboard = (operation: Extract<TuiError['reason'], { readonly _tag: 'Clipboard' }>['operation'], status: Extract<TuiError['reason'], { readonly _tag: 'Clipboard' }>['status'], subject: string) => TuiError.of({ _tag: 'Clipboard', operation, status }, subject);
    static readonly devtools = (subject: string, server?: string) => TuiError.of({ _tag: 'DevTools', ...(server === undefined ? undefined : { server }) }, subject);
    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Launch' ? 'Error' : 'Warn';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiError };
