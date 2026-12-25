import type { EngineInterface, Next } from 'claude-code';
import { Effect } from 'effect';
import { ModError } from '#/errors';
import type { Dispatch } from '#/host/dispatch';
import type { SessionState } from '#/host/session-state';
import { startRuntime } from '#/host/start-runtime';
import type { Mod } from '#/mod';

// --- [OPERATIONS] ----------------------------------------------------------------------

function runHook<A, S, I, O>($: EngineInterface, mod: Mod<A, S>, next: ((input: I) => Promise<O>) & Pick<Next, 'event' | 'signal'>, body: (proceed: (input: I) => Effect.Effect<O, ModError>) => Effect.Effect<NoInfer<O>, object, Dispatch | SessionState | Mod<A, S>['Services']>): Promise<O> {
    return startRuntime($, mod)(
        next,
        Effect.suspend(() => body((input) => Effect.tryPromise({ try: () => next(input), catch: ModError.from({ _tag: 'Failed', event: next.event }, 'next') }))),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { runHook };
