import { ReasonError } from '@rasm/errors/reason';
import { Array, DateTime, Duration, Effect, Option, Record, Schema, Struct } from 'effect';
import { HttpServerRespondable } from 'effect/http';
import { problemResponse } from '#/message/problem-response';

// --- [VALUES] --------------------------------------------------------------------------

const responses = {
    ...Struct.Record(['DisallowedProtocol', 'DisallowedCredentials', 'DisallowedPort', 'DisallowedHost', 'DisallowedAddress'], { status: 'UnprocessableEntity', severity: 'Warn' } as const),
    DisallowedRedirect: { status: 'BadGateway', severity: 'Warn' },
    ...Struct.Record(['Unsigned', 'Mismatch', 'Stale'], { status: 'Unauthorized', severity: 'Info' } as const),
    ...Struct.Record(['DisallowedOrigin', 'DisallowedAuthority'], { status: 'Forbidden', severity: 'Warn' } as const),
} as const;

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
