import type { EngineInterface, HookStream, StreamNext } from 'claude-code';
import { Cause, Channel, Effect, Exit, Pull, Scope } from 'effect';
import { runEffect } from '#/host/run-effect';
import { startRuntime } from '#/host/runtime';
import type { Failure, Mod, Provided } from '#/mod';

// --- [OPERATIONS] ----------------------------------------------------------------------

async function* streamHook<A, S, I, C extends object, O>(
    $: EngineInterface,
    mod: Mod<A, S>,
    next: ((input: I) => HookStream<C, O>) & Pick<StreamNext, 'event' | 'signal'>,
    body: (proceed: (input: I) => Channel.Channel<C, Cause.UnknownError, O>) => Channel.Channel<NoInfer<C>, Failure, NoInfer<O>, unknown, unknown, unknown, NoInfer<A> | Provided>,
): AsyncGenerator<C, O> {
    const runtime = startRuntime($, mod);
    const scope = Scope.makeUnsafe();
    try {
        const pull = await runEffect(
            runtime,
            next,
            Effect.suspend(() =>
                Channel.toPullScoped(
                    body((input) => Channel.fromAsyncIterable(next(input), (cause) => new Cause.UnknownError(cause, `${next.event} failed`))),
                    scope,
                ),
            ),
        );
        const step = pull.pipe(
            Effect.map((value): IteratorResult<C, O> => ({ done: false, value })),
            Pull.catchDone((value) => Effect.succeed<IteratorResult<C, O>>({ done: true, value })),
        );
        return yield* { [Symbol.asyncIterator]: () => ({ next: () => runEffect(runtime, next, step), throw: (cause: Error) => Promise.reject(cause) }) };
    } finally {
        await runtime.runPromise(Scope.close(scope, Exit.void));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { streamHook };
