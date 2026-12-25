import { UndefinedOr } from 'effect';
import { type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';
import { message } from 'statuses';

// --- [OPERATIONS] ----------------------------------------------------------------------

const problemResponse = (literal: HttpStatus.Literal, members?: Omit<ProblemDetails.ProblemDetails, 'type' | 'status' | 'title'>): HttpServerResponse.HttpServerResponse => {
    const status = HttpStatus.fromLiteral(literal);
    return ProblemDetails.toResponse({ ...members, type: ProblemDetails.blankType, status, ...UndefinedOr.map(message[status], (title) => ({ title })) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { problemResponse };
