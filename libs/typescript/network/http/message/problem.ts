import { Cause, Effect, ErrorReporter, type Filter, Option, Result } from 'effect';
import { HttpMiddleware, type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';
import { message } from 'statuses';
import type { HttpSecurityError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const securityStatuses = {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const blank = (literal: HttpStatus.Literal, members?: Omit<ProblemDetails.ProblemDetails, 'type' | 'status' | 'title'>): HttpServerResponse.HttpServerResponse => {
    const status = HttpStatus.fromLiteral(literal);
    return ProblemDetails.toResponse({
        ...members,
        type: ProblemDetails.blankType,
        status,
        ...Option.fromUndefinedOr(message[status]).pipe(
            Option.map((title) => ({ title })),
            Option.getOrUndefined,
        ),
    });
};

const fromHttpSecurityError = (error: HttpSecurityError): HttpServerResponse.HttpServerResponse => blank(securityStatuses[error.reason._tag]);

const respond =
    <EIn, Fail>(map: Filter.Filter<EIn, HttpServerResponse.HttpServerResponse, Fail>) =>
    <A, E extends EIn, R>(effect: Effect.Effect<A, E, R>) =>
        effect.pipe(
            Effect.tapCause((cause) => ErrorReporter.report(cause).pipe(Effect.when(Cause.findError(cause).pipe(Result.flatMap(map), Result.isSuccess, Effect.succeed)))),
            Effect.catchFilter(map, Effect.succeed),
        );

const middleware = <Fail>(map: Filter.Filter<unknown, HttpServerResponse.HttpServerResponse, Fail>) => HttpMiddleware.make(respond(map));

const Problem = { blank, respond, middleware, fromHttpSecurityError } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Problem };
