import { ErrorReporter, type LogLevel, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class HttpSecurityError extends Schema.TaggedError<HttpSecurityError, { readonly brand: unique symbol }>()('HttpSecurityError', {
    reason: Schema.TaggedUnion({
        Protocol: { protocol: Schema.String },
        Credentials: {},
        Port: { port: Schema.Int },
        Host: { host: Schema.String },
        Address: { address: Schema.String },
        Redirect: { location: Schema.String },
        Unsigned: {},
        Mismatch: {},
        Stale: { skew: Schema.Duration },
    }),
    subject: Schema.String,
    message: Schema.String,
}) {
    static readonly of = (reason: HttpSecurityError['reason'], subject: string) => HttpSecurityError.make({ reason, subject, message: [subject, 'refused', String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });
    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Warn';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSecurityError };
