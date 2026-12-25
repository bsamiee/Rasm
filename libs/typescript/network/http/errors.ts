import { ReasonError } from '@rasm/errors/reason';
import { Array, DateTime, Duration, Effect, type LogLevel, Option, Record, Schema } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';
import { problemResponse } from '#/message/problem-response';

// --- [VALUES] --------------------------------------------------------------------------

const responses = {
    DisallowedProtocol: { status: 'UnprocessableEntity', severity: 'Warn' },
    DisallowedCredentials: { status: 'UnprocessableEntity', severity: 'Warn' },
    DisallowedPort: { status: 'UnprocessableEntity', severity: 'Warn' },
    DisallowedHost: { status: 'UnprocessableEntity', severity: 'Warn' },
    DisallowedAddress: { status: 'UnprocessableEntity', severity: 'Warn' },
    DisallowedRedirect: { status: 'BadGateway', severity: 'Warn' },
    Unsigned: { status: 'Unauthorized', severity: 'Info' },
    Mismatch: { status: 'Unauthorized', severity: 'Info' },
    Stale: { status: 'Unauthorized', severity: 'Info' },
    DisallowedOrigin: { status: 'Forbidden', severity: 'Warn' },
    DisallowedAuthority: { status: 'Forbidden', severity: 'Warn' },
} as const satisfies Record.ReadonlyRecord<string, { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>;

// --- [TYPES] ---------------------------------------------------------------------------

class HttpError extends ReasonError.tagged<HttpError>()(
    'HttpError',
    {
        DisallowedProtocol: { protocol: Schema.String },
        DisallowedCredentials: {},
        DisallowedPort: { port: Schema.Int },
        DisallowedHost: { host: Schema.String },
        DisallowedAddress: { address: Schema.String, range: Schema.String },
        DisallowedRedirect: { location: Schema.String },
        Unsigned: {},
        Mismatch: {},
        Stale: { skew: Schema.Duration },
        DisallowedOrigin: { origin: Schema.optionalKey(Schema.String), site: Schema.optionalKey(Schema.String) },
        DisallowedAuthority: { authority: Schema.optionalKey(Schema.String) },
    },
    { severity: Record.map(responses, ({ severity }) => severity) },
) {
    static readonly rejectStale = (subject: string, tolerance: Duration.Duration, { issued, expires = Option.none() }: { readonly issued: Option.Option<DateTime.Utc>; readonly expires?: Option.Option<DateTime.Utc> }) =>
        Effect.flatMap(DateTime.now, (now) =>
            Array.findFirst([...Option.toArray(issued).map((issuedAt) => issuedAt.pipe(DateTime.distance(now), Duration.abs)), ...Option.toArray(expires).map(DateTime.distance(now))], Duration.isGreaterThan(tolerance)).pipe(
                Option.map((skew) => HttpError.of({ _tag: 'Stale', skew }, subject)),
                Effect.transposeOption,
                Effect.asVoid,
            ),
        );

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problemResponse(responses[this.reason._tag].status));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpError };
