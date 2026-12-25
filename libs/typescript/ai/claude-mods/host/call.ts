import type { EventName } from 'claude-code';
import { Effect, Predicate } from 'effect';
import { ModError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const DENIED = /^[^:]+: \$\.[\w.]+: (?<detail>[\s\S]*)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Denied = { readonly deny: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDenied = (answer: unknown): answer is Denied => Predicate.hasProperty(answer, 'deny') && Predicate.isString(answer.deny);

const call = <A>(event: EventName, subject: string, run: (signal: AbortSignal) => PromiseLike<A>): Effect.Effect<Exclude<A, Denied>, ModError> =>
    Effect.tryPromise({
        try: run,
        catch: (cause) => {
            const detail = Error.isError(cause) ? DENIED.exec(cause.message)?.groups?.['detail'] : undefined;
            return ModError.of(detail === undefined ? { _tag: 'Failed', event } : { _tag: 'Refused', event, detail }, subject, cause);
        },
    }).pipe(
        Effect.filterOrElse(
            (answer): answer is Exclude<A, Denied> => !isDenied(answer),
            (answer) => ModError.of({ _tag: 'Refused', event, ...(isDenied(answer) && { detail: answer.deny }) }, subject, answer),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { call };
