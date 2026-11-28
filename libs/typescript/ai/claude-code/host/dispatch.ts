import type { Args, Chunk, EventName, EventResult, Frozen, HookStream, Next, StreamingEventName, StreamNext } from 'claude-code';
import { Cause, Channel, Effect, Exit, Formatter, HashSet, type ManagedRuntime, Option, PlatformError, Predicate, Pull, Record, Ref, Scope } from 'effect';
import type { Agent, Tool } from '#/host/mod';
import { call } from '#/host/platform';
import { Plugin } from '#/session/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type Picked = 'budget' | 'signal' | 'origin';
type Proceed<N extends EventName> = ((input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, PlatformError.PlatformError>) & Pick<Next<N>, Picked>;
type Onward<N extends StreamingEventName> = ((input: Frozen<Args<N>>) => Channel.Channel<Chunk<N>, Cause.UnknownError, EventResult<N>>) & Pick<StreamNext<N>, Picked>;
type Hook<N extends EventName, R, F> = (e: Frozen<Args<N>>, next: Proceed<N>) => Effect.Effect<EventResult<N>, F, R>;
type StreamHook<N extends StreamingEventName, R, F> = (e: Frozen<Args<N>>, next: Onward<N>) => Channel.Channel<Chunk<N>, F, EventResult<N>, unknown, unknown, unknown, R>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const carry = <G extends object>(run: G, next: Pick<Next, Picked>) => Object.defineProperty(Object.assign(run, { budget: next.budget, signal: next.signal, origin: next.origin }), 'budget', { get: () => next.budget });
const dispatch = <N extends EventName, R, F>(tables: readonly { readonly [K in N]?: Hook<K, R, F> }[], e: Frozen<Args<N>>, next: ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, Picked | 'event'>): Effect.Effect<EventResult<N>, PlatformError.PlatformError, R> =>
    Effect.flatMap(Effect.context<R>(), (context) => {
        const lower = (failure: F | PlatformError.PlatformError) => (PlatformError.isPlatformError(failure) ? failure : PlatformError.systemError({ _tag: 'Unknown', module: 'hook', method: next.event, description: Formatter.format(failure), cause: failure }));
        const proceed = tables.reduceRight<Proceed<N>>(
            (onward, table) =>
                Option.match(Option.fromUndefinedOr(table[next.event]), {
                    onNone: () => onward,
                    onSome: (hook) => carry((input: Frozen<Args<N>>) => hook(input, onward).pipe(Effect.provideContext(context), Effect.mapError(lower)), next),
                }),
            carry((input: Frozen<Args<N>>) => call(next.event, 'next', () => next(input)), next),
        );
        return proceed(e);
    });
const runHook = <A, E, R, X>(runtime: ManagedRuntime.ManagedRuntime<R, X>, effect: Effect.Effect<A, E, R>, signal: AbortSignal): Promise<A> =>
    runtime.runPromise(effect, { signal }).catch((error: unknown) => {
        signal.throwIfAborted();
        throw error;
    });
const findDeclared = <A>(named: Record.ReadonlyRecord<string, string>, declarations: Record.ReadonlyRecord<string, A>, full: string) =>
    Option.flatMap(
        Record.findFirst(named, (name) => name === full),
        ([key]) => Option.map(Record.get(declarations, key), (declaration) => [key, declaration] as const),
    );
const explain = (cause: Cause.Cause<unknown>) => {
    const squashed = Cause.squash(cause);
    return Predicate.isError(squashed) ? squashed.message : Formatter.format(squashed);
};
const blockOnce =
    <N extends 'classic.Stop' | 'classic.SubagentStop', R, F>(hook: Hook<N, R, F>): Hook<N, R | Plugin, F | PlatformError.PlatformError> =>
    (e, next) =>
        e.stop_hook_active
            ? next(e)
            : Effect.gen(function* () {
                  const [result, { blocked }] = yield* Effect.all([hook(e, next), Plugin]);
                  const { block } = result;
                  const fresh = block === undefined || (yield* Ref.modify(blocked, (held) => [!HashSet.has(held, [e.agent_id, block]), HashSet.add(held, [e.agent_id, block])] as const));
                  return fresh ? result : yield* next(e);
              });
const route = <R, F>(tools: Record.ReadonlyRecord<string, Tool<R, F>>, agents: Record.ReadonlyRecord<string, Agent>) => ({
    matchers: {
        'tool.run': { tool: new RegExp(`^mcp__(?:(?!__)[^])+__(?:${Record.keys(tools).map(RegExp.escape).join('|')})$`, 'u') },
        'agent.offer': { agent: new RegExp(`^[^:]+:(?:${Record.keys(agents).map(RegExp.escape).join('|')})$`, 'u') },
    },
    hooks: {
        'tool.run': (e, next) =>
            Plugin.use(({ tools: named }) =>
                Option.match(findDeclared(named, tools, e.tool), {
                    onNone: () => next(e),
                    onSome: ([key, tool]) => Effect.catchCause(tool.run(e, next), (cause) => Effect.as(Effect.logWarning('tool failed', cause).pipe(Effect.annotateLogs({ tool: key })), { deny: `${key}: ${explain(cause)}` })),
                }),
            ),
        'agent.offer': (e, next) =>
            Plugin.use(({ name, agents: named }) =>
                Option.match(findDeclared(named, agents, e.agent), {
                    onNone: () => next(e),
                    onSome: ([, { isOffered }]) => (isOffered || next.origin.plugin === name ? next(e) : Effect.succeed({ isOffered: false })),
                }),
            ),
    } satisfies { readonly [N in 'tool.run' | 'agent.offer']: Hook<N, R | Plugin, PlatformError.PlatformError> },
});
const stream = <N extends StreamingEventName, R, E, F>(e: Frozen<Args<N>>, next: ((input: Frozen<Args<N>>) => HookStream<Chunk<N>, EventResult<N>>) & Pick<StreamNext<N>, Picked | 'event'>, hook: StreamHook<N, R, F>, runtime: ManagedRuntime.ManagedRuntime<R, E>): AsyncGenerator<Chunk<N>, EventResult<N>> => {
    const onward: Onward<N> = carry((input: Frozen<Args<N>>) => Channel.fromAsyncIterable(next(input), (cause) => new Cause.UnknownError(cause, `${next.event} next failed`)), next);
    const scope = Scope.makeUnsafe();
    const close = Scope.close(scope, Exit.void);
    const pulled = Channel.mapError(hook(e, onward), (error) => new Cause.UnknownError(error, `${next.event} hook failed`));
    const read = Channel.toPullScoped(pulled, scope).pipe(
        Effect.cached,
        Effect.runSync,
        Effect.flatten,
        Effect.map((value): IteratorResult<Chunk<N>, EventResult<N>> => ({ done: false, value })),
        Pull.catchDone((value) => Effect.succeed<IteratorResult<Chunk<N>, EventResult<N>>>({ done: true, value })),
        Effect.onExit((exit) => (Exit.isSuccess(exit) && exit.value.done !== true ? Effect.void : close)),
    );
    const generator: AsyncGenerator<Chunk<N>, EventResult<N>> = {
        next: () => runHook(runtime, read, next.signal),
        return: (value) => Promise.all([runtime.runPromise(close), value]).then(([, held]) => ({ done: true, value: held })),
        throw: (error: unknown) => runtime.runPromise(Effect.andThen(close, Effect.die(error))),
        [Symbol.asyncIterator]: () => generator,
        [Symbol.asyncDispose]: () => runtime.runPromise(close),
    };
    return generator;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { blockOnce, dispatch, type Hook, type Proceed, route, runHook, stream, type StreamHook };
