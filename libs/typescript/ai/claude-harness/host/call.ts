import { systemError } from '@rasm/process/posix/errno';
import type { EventName } from 'claude-code';
import { Effect, Formatter, Function, PlatformError, Predicate, Schema, String } from 'effect';
import { HarnessError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Request<A> = ((signal: AbortSignal) => PromiseLike<A>) | { readonly run: (signal: AbortSignal) => PromiseLike<A>; readonly refusal: (answer: A) => string | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHarnessError = Schema.is(HarnessError);
const splitEvent = (event: EventName) => {
    const [module, ...method] = String.split(event, '.');
    return { module, method: method.join('.') };
};
const invoke = <A, E>(request: Request<A>, onError: (cause: unknown) => E, onRefusal: (detail: string, answer: A) => E): Effect.Effect<A, E> => {
    const { run, refusal } = Predicate.isFunction(request) ? { run: request, refusal: Function.constUndefined } : request;
    return Effect.tryPromise({ try: run, catch: onError }).pipe(
        Effect.flatMap((answer) => {
            const refused = refusal(answer);
            return refused === undefined ? Effect.succeed(answer) : Effect.fail(onRefusal(refused, answer));
        }),
    );
};
const HostCall = {
    platform: <A>(event: EventName, subject: string, request: Request<A>) =>
        invoke<A, PlatformError.PlatformError>(
            request,
            (cause) => {
                const description = Error.isError(cause) && cause.message !== '' ? cause.message : Formatter.format(cause);
                return PlatformError.isPlatformError(cause) ? cause : systemError({ ...splitEvent(event), pathOrDescriptor: subject, description, cause, code: / failed(?: to start)?: (?<code>E[0-9A-Z]+)(?::|$)/v.exec(description)?.groups?.['code'] });
            },
            (detail, answer) => PlatformError.systemError({ _tag: 'Unknown', ...splitEvent(event), pathOrDescriptor: subject, description: detail === '' ? Formatter.format(answer) : detail, cause: answer }),
        ),
    engine: <A>(event: EventName, subject: string, request: Request<A>) =>
        invoke<A, HarnessError>(
            request,
            (cause) => (isHarnessError(cause) ? cause : HarnessError.of({ _tag: 'Failed', event }, subject, cause)),
            (detail, answer) => HarnessError.of({ _tag: 'Refused', event, ...(detail !== '' && { detail }) }, subject, answer),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostCall };
