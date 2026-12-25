import { ReasonError } from '@rasm/errors/reason';
import { Array, DateTime, Duration, Effect, Option, Schema } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';
import { problem } from '#/message/problem';

// --- [TYPES] ---------------------------------------------------------------------------

class HttpSecurityError extends ReasonError.tagged<HttpSecurityError>()(
    'HttpSecurityError',
    {
        Protocol: { protocol: Schema.String },
        Credentials: {},
        Port: { port: Schema.Int },
        Host: { host: Schema.String },
        Address: { address: Schema.String },
        Redirect: { location: Schema.String },
        Unsigned: {},
        Mismatch: {},
        Stale: { skew: Schema.Duration },
        Origin: { origin: Schema.optionalKey(Schema.String), site: Schema.optionalKey(Schema.String) },
        Authority: { authority: Schema.optionalKey(Schema.String) },
    },
    { severity: { Protocol: 'Warn', Credentials: 'Warn', Port: 'Warn', Host: 'Warn', Address: 'Warn', Redirect: 'Warn', Unsigned: 'Info', Mismatch: 'Info', Stale: 'Info', Origin: 'Warn', Authority: 'Warn' } },
) {
    static readonly #statuses = {
        Protocol: 'UnprocessableEntity',
        Credentials: 'UnprocessableEntity',
        Port: 'UnprocessableEntity',
        Host: 'UnprocessableEntity',
        Address: 'UnprocessableEntity',
        Redirect: 'BadGateway',
        Unsigned: 'Unauthorized',
        Mismatch: 'Unauthorized',
        Stale: 'Unauthorized',
        Origin: 'Forbidden',
        Authority: 'Forbidden',
    } as const satisfies Record<HttpSecurityError['reason']['_tag'], HttpStatus.Literal>;

    static readonly rejectStale = (subject: string, tolerance: Duration.Duration, { issued, expires = Option.none() }: { readonly issued: Option.Option<DateTime.Utc>; readonly expires?: Option.Option<DateTime.Utc> }) =>
        Effect.flatMap(DateTime.now, (now) =>
            Array.findFirst([...Option.toArray(issued).map((at) => at.pipe(DateTime.distance(now), Duration.abs)), ...Option.toArray(expires).map(DateTime.distance(now))], Duration.isGreaterThan(tolerance)).pipe(
                Option.map((skew) => HttpSecurityError.of({ _tag: 'Stale', skew }, subject)),
                Effect.transposeOption,
                Effect.asVoid,
            ),
        );

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problem(HttpSecurityError.#statuses[this.reason._tag]));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSecurityError };
