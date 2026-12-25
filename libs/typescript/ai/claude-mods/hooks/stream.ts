import type { EngineInterface, HookStream, StreamNext } from 'claude-code';
import { Cause, Channel, Effect, Exit, Option, Pull, Scope } from 'effect';
import { startRuntime } from '#/host/start-runtime';
import type { Mod } from '#/mod';

// --- [OPERATIONS] ----------------------------------------------------------------------

async function* drain<R, C, O>(run: <X>(next: Pick<StreamNext, 'event'> & Partial<Pick<StreamNext, 'signal'>>, effect: Effect.Effect<X, unknown, R>) => Promise<X>, next: Pick<StreamNext, 'event' | 'signal'>, answer: Channel.Channel<C, object, O, unknown, unknown, unknown, R>): AsyncGenerator<C, O> {
    const scope = Scope.makeUnsafe();
    try {
        const pull = await run(next, Channel.toPullScoped(answer, scope));
        const step = pull.pipe(
            Effect.map((value): IteratorResult<C, O> => ({ done: false, value })),
            Pull.catchDone((value) => Effect.succeed<IteratorResult<C, O>>({ done: true, value })),
        );
        return yield* { [Symbol.asyncIterator]: () => ({ next: () => run(next, step), throw: (cause: Error) => Promise.reject(cause) }) };
    } finally {
        await run({ event: next.event }, Scope.close(scope, Exit.void));
    }
}

async function* streamHook<A, S, I, C extends object, O>(
    $: EngineInterface,
    mod: Mod<A, S>,
    e: I,
    next: ((input: I) => HookStream<C, O>) & Pick<StreamNext, 'event' | 'signal'>,
    body: (proceed: (input: I) => Channel.Channel<C, Cause.UnknownError, O>) => Effect.Effect<Option.Option<Channel.Channel<NoInfer<C>, object, NoInfer<O>, unknown, unknown, unknown, Mod<A, S>['Services']>>, object, Mod<A, S>['Services']>,
): AsyncGenerator<C, O> {
    const run = startRuntime($, mod);
    const answer = await run(
        next,
        Effect.suspend(() => body((input) => Channel.fromAsyncIterable(next(input), (cause) => new Cause.UnknownError(cause, `${next.event} failed`)))),
    );
    return yield* Option.match(answer, { onNone: () => next(e), onSome: (channel) => drain(run, next, channel) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { streamHook };
