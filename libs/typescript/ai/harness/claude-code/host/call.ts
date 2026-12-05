import { classifyErrno } from '@rasm/process/errno';
import type { EventName } from 'claude-code';
import { Effect, Formatter, Function, PlatformError, Predicate, String } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const splitEvent = (event: EventName) => {
    const [module, ...method] = String.split(event, '.');
    return { module, method: method.join('.') };
};
const engineError = (event: EventName, subject: string) => (cause: unknown) => {
    if (PlatformError.isPlatformError(cause)) {
        return cause;
    }
    const description = Error.isError(cause) && cause.message !== '' ? cause.message : Formatter.format(cause);
    const code = Predicate.hasProperty(cause, 'code') && Predicate.isString(cause.code) ? cause.code : / failed(?: to start)?: (?<code>E[A-Z0-9]+)$/u.exec(description)?.groups?.['code'];
    return PlatformError.systemError({
        _tag: classifyErrno(code),
        ...splitEvent(event),
        pathOrDescriptor: subject,
        description,
        cause,
    });
};
const call = Effect.fnUntraced(function* <A>(event: EventName, subject: string, run: (signal: AbortSignal) => PromiseLike<A>, refusal: (answer: A) => string | undefined = Function.constUndefined) {
    const answer = yield* Effect.tryPromise({ try: run, catch: engineError(event, subject) });
    const refused = refusal(answer);
    if (refused === undefined) {
        return answer;
    }
    return yield* PlatformError.systemError({
        _tag: 'Unknown',
        ...splitEvent(event),
        pathOrDescriptor: subject,
        description: refused === '' ? Formatter.format(answer) : refused,
        cause: answer,
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { call };
