import type { EngineInterface, Next } from 'claude-code';
import { Effect } from 'effect';
import { ModError } from '#/errors';
import type { Dispatch } from '#/host/dispatch';
import { runEffect } from '#/host/run-effect';
import { startRuntime } from '#/host/runtime';
import type { Failure, Mod, Provided } from '#/mod';

// --- [OPERATIONS] ----------------------------------------------------------------------

function runHook<A, S, I, O>($: EngineInterface, mod: Mod<A, S>, next: ((input: I) => Promise<O>) & Pick<Next, 'event' | 'signal'>, body: (proceed: (input: I) => Effect.Effect<O, ModError>) => Effect.Effect<NoInfer<O>, Failure, Dispatch | NoInfer<A> | Provided>): Promise<O> {
    const proceed = (input: I) => Effect.tryPromise({ try: () => next(input), catch: ModError.from({ _tag: 'Failed', event: next.event }, 'next') });
    return runEffect(
        startRuntime($, mod),
        next,
        Effect.suspend(() => body(proceed)),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { runHook };
