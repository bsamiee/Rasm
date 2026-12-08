import { Option } from 'effect';
import { type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';
import { message } from 'statuses';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Problem = {
    blank: (literal: HttpStatus.Literal, members?: Omit<ProblemDetails.ProblemDetails, 'type' | 'status' | 'title'>): HttpServerResponse.HttpServerResponse => {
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
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Problem };
