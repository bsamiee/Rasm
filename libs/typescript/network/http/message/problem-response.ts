import { UndefinedOr } from 'effect';
import { type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';
import { message } from 'statuses';

// --- [OPERATIONS] ----------------------------------------------------------------------

const problemResponse = (status: HttpStatus.Literal, members?: Omit<ProblemDetails.ProblemDetails, 'type' | 'status' | 'title'>): HttpServerResponse.HttpServerResponse => {
    const code = HttpStatus.fromLiteral(status);
    return ProblemDetails.toResponse({ ...members, type: ProblemDetails.blankType, status: code, ...UndefinedOr.map(message[code], (title) => ({ title })) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { problemResponse };
