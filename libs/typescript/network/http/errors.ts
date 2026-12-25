import { ReasonError } from '@rasm/errors/reason';
import { Array, DateTime, Duration, Effect, Option, Schema } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';
import { problemResponse } from '#/message/problem-response';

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
    { severity: { DisallowedProtocol: 'Warn', DisallowedCredentials: 'Warn', DisallowedPort: 'Warn', DisallowedHost: 'Warn', DisallowedAddress: 'Warn', DisallowedRedirect: 'Warn', Unsigned: 'Info', Mismatch: 'Info', Stale: 'Info', DisallowedOrigin: 'Warn', DisallowedAuthority: 'Warn' } },
) {
    static readonly #statuses = {
        DisallowedProtocol: 'UnprocessableEntity',
        DisallowedCredentials: 'UnprocessableEntity',
        DisallowedPort: 'UnprocessableEntity',
        DisallowedHost: 'UnprocessableEntity',
        DisallowedAddress: 'UnprocessableEntity',
        DisallowedRedirect: 'BadGateway',
        Unsigned: 'Unauthorized',
        Mismatch: 'Unauthorized',
        Stale: 'Unauthorized',
        DisallowedOrigin: 'Forbidden',
        DisallowedAuthority: 'Forbidden',
    } as const satisfies Record<HttpError['reason']['_tag'], HttpStatus.Literal>;

    static readonly rejectStale = (subject: string, tolerance: Duration.Duration, { issued, expires = Option.none() }: { readonly issued: Option.Option<DateTime.Utc>; readonly expires?: Option.Option<DateTime.Utc> }) =>
        Effect.flatMap(DateTime.now, (now) =>
            Array.findFirst([...Option.toArray(issued).map((issuedAt) => issuedAt.pipe(DateTime.distance(now), Duration.abs)), ...Option.toArray(expires).map(DateTime.distance(now))], Duration.isGreaterThan(tolerance)).pipe(
                Option.map((skew) => HttpError.of({ _tag: 'Stale', skew }, subject)),
                Effect.transposeOption,
                Effect.asVoid,
            ),
        );

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problemResponse(HttpError.#statuses[this.reason._tag]));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpError };
