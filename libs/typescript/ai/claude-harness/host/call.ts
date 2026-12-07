import { systemError } from '@rasm/process/errno';
import type { EventName } from 'claude-code';
import { Effect, Formatter, Function, PlatformError, Predicate, String } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const splitEvent = (event: EventName) => {
    const [module, ...method] = String.split(event, '.');
    return { module, method: method.join('.') };
};
const call = Effect.fnUntraced(function* <A>(event: EventName, subject: string, request: ((signal: AbortSignal) => PromiseLike<A>) | { readonly run: (signal: AbortSignal) => PromiseLike<A>; readonly refusal: (answer: A) => string | undefined }) {
    const { run, refusal } = Predicate.isFunction(request) ? { run: request, refusal: Function.constUndefined } : request;
    const answer = yield* Effect.tryPromise({
        try: run,
        catch: (cause) => {
            const description = Error.isError(cause) && cause.message !== '' ? cause.message : Formatter.format(cause);
            return PlatformError.isPlatformError(cause) ? cause : systemError({ ...splitEvent(event), pathOrDescriptor: subject, description, cause, code: / failed(?: to start)?: (?<code>E[A-Z0-9]+)$/u.exec(description)?.groups?.['code'] });
        },
    });
    const refused = refusal(answer);
    return refused === undefined ? answer : yield* PlatformError.systemError({ _tag: 'Unknown', ...splitEvent(event), pathOrDescriptor: subject, description: refused === '' ? Formatter.format(answer) : refused, cause: answer });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { call };
