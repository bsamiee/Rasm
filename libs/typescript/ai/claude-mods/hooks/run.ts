import type { EngineInterface, Next } from 'claude-code';
import { Effect } from 'effect';
import { ModError } from '#/errors';
import type { Dispatch } from '#/host/dispatch';
import type { SessionState } from '#/host/session-state';
import { startRuntime } from '#/host/start-runtime';
import type { Mod } from '#/mod';

// --- [TYPES] ---------------------------------------------------------------------------

type Hook<A, S, O> = Effect.Effect<O, object, Dispatch | SessionState | Mod<A, S>['Services']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

function runHook<A, S, I, O>($: EngineInterface, mod: Mod<A, S>, next: ((input: I) => Promise<O>) & Pick<Next, 'event' | 'signal'>, body: ((proceed: (input: I) => Effect.Effect<O, ModError>) => Hook<A, S, NoInfer<O>>) | { readonly input: NoInfer<I>; readonly before?: Hook<A, S, unknown> }): Promise<O> {
    const proceed = (input: I) => Effect.tryPromise({ try: () => next(input), catch: ModError.from({ _tag: 'Failed', event: next.event }, 'next') });
    return startRuntime($, mod)(next, typeof body === 'function' ? Effect.suspend(() => body(proceed)) : Effect.andThen(body.before ?? Effect.void, proceed(body.input)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { runHook };
