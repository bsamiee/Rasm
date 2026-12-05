import type { Args, Caught, Chunk, EngineInterface, EventName, EventResult, Frozen, HookStream, Next, On, RenderElement, RenderInput, StreamingEventName, StreamNext, ThemeSetArgs, ToolSpec, TurnStepInput, TurnStepResult } from 'claude-code';
import { Array, Cause, Channel, Effect, Exit, Formatter, Function, HashSet, Layer, ManagedRuntime, MutableRef, Option, PlatformError, Predicate, Pull, Record, Ref, Schema, Scope, Struct, SubscriptionRef } from 'effect';
import { Tool as AiTool } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { Engine } from '#/engine';
import { call } from '#/host/call';
import { makeEngine } from '#/host/engine';
import { makePlatform } from '#/host/platform';
import { makeUi } from '#/host/ui';
import { Mod } from '#/mod';
import { Ledger } from '#/session/ledger';
import { Ui } from '#/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Provided = Layer.Success<ReturnType<typeof makePlatform>> | Engine | Ui | Ledger;
type Failure = Error | { readonly _tag: string };
type Meta = 'budget' | 'signal' | 'origin';
type NonStreamingEvent = Exclude<EventName, StreamingEventName>;
type RawNext<N extends NonStreamingEvent> = ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, Meta | 'event'>;
type RenderNext<C extends 'AbovePrompt'> = ((e: Frozen<RenderInput<C>>) => Promise<RenderElement>) & Pick<Next, 'signal'>;
type Proceed<N extends NonStreamingEvent> = ((input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, PlatformError.PlatformError>) & Pick<Next<N>, Meta>;
type Hook<N extends NonStreamingEvent, R> = (e: Frozen<Args<N>>, next: Proceed<N>) => Effect.Effect<EventResult<N>, Failure, R>;
type HookTable<R> = { readonly [N in NonStreamingEvent]?: Hook<N, R> | undefined };
type TurnStepHook<R> = NonNullable<NonNullable<Mod<R>['hooks']>['turn.step']>;
type CompiledTool<R> = Readonly<{
    spec: Omit<ToolSpec, 'name'>;
    run: (e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<EventResult<'tool.run'>, Failure, R>;
}>;
type AgentSpec = NonNullable<Mod['agents']>[string];
type ToolEntry<R> = Omit<ToolSpec, 'name' | 'inputSchema'> & {
    readonly input: Schema.Decoder<unknown, R>;
    run(input: unknown, e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>): Effect.Effect<EventResult<'tool.run'>, Failure, R>;
};
type ThemeObservation = readonly [revision: number, held: Option.Option<{ readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> }>];
type LayerInput = Layer.Layer<never, Failure, Provided>;
type ToolsFor<A> = Record.ReadonlyRecord<string, Schema.Decoder<unknown, NoInfer<A> | Provided>>;
type FirstMod<A, Extra, S, T extends ToolsFor<A | Extra>> = Omit<Mod<NoInfer<A> | NoInfer<Extra>, S, T>, 'layer'> & {
    readonly layer?: Layer.Layer<A, Failure, Provided>;
};
type ExtraMod<R, B = never, T extends ToolsFor<R | B> = ToolsFor<R | B>> = Omit<Mod<NoInfer<R> | NoInfer<B>, never, T>, 'band' | 'render' | 'layer'> & {
    readonly layer?: Layer.Layer<B, Failure, Provided>;
    readonly band?: never;
    readonly render?: never;
};
interface Live<R, S> {
    readonly runtime: ManagedRuntime.ManagedRuntime<R | Provided, Failure>;
    readonly ui: ReturnType<typeof makeUi<S, R | Provided>>;
    readonly turns: Parameters<typeof makeEngine>[1];
}
interface MountState<R, S> {
    readonly layer: Layer.Layer<R, Failure, Provided>;
    readonly tables: readonly HookTable<R | Provided>[];
    readonly tools: Record.ReadonlyRecord<string, CompiledTool<R | Provided>>;
    readonly agents: Record.ReadonlyRecord<string, AgentSpec>;
    readonly live: MutableRef.MutableRef<Option.Option<Live<R, S>>>;
    readonly observedTheme: Ref.Ref<ThemeObservation>;
    readonly render?: Parameters<typeof makeUi<S, R | Provided>>[1]['render'];
    readonly band?: NonNullable<Mod<R, S>['band']>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const attachNextMeta = <F extends object>(fn: F, next: Pick<Next, Meta>) => Object.defineProperty(Object.assign(fn, { budget: next.budget, signal: next.signal, origin: next.origin }), 'budget', { get: () => next.budget });
const settle = <A, E, R, X>(runtime: ManagedRuntime.ManagedRuntime<R, X>, effect: Effect.Effect<A, E, R>, signal: AbortSignal): Promise<A> =>
    runtime.runPromise(effect, { signal }).catch((error: unknown) => {
        signal.throwIfAborted();
        throw error;
    });
const dispatch = <N extends NonStreamingEvent, R>(tables: readonly { readonly [K in N]?: Hook<K, R> | undefined }[], e: Frozen<Args<N>>, next: RawNext<N>): Effect.Effect<EventResult<N>, PlatformError.PlatformError, R> =>
    Effect.flatMap(Effect.context<R>(), (context) => {
        const toPlatformError = (failure: Failure) => (PlatformError.isPlatformError(failure) ? failure : PlatformError.systemError({ _tag: 'Unknown', module: 'hook', method: next.event, description: Formatter.format(failure), cause: failure }));
        const proceed = tables.reduceRight<Proceed<N>>(
            (onward, table) => {
                const hook = table[next.event];
                if (hook === undefined) {
                    return onward;
                }
                return attachNextMeta((input: Frozen<Args<N>>) => hook(input, onward).pipe(Effect.provideContext(context), Effect.mapError(toPlatformError)), next);
            },
            attachNextMeta((input: Frozen<Args<N>>) => call(next.event, 'next', () => next(input)), next),
        );
        return proceed(e);
    });
const buildTurnStepReply = (e: Frozen<TurnStepInput>, { answer, toolUses }: Pick<TurnStepResult, 'answer' | 'toolUses'>) => {
    const text = answer === '' ? [] : [{ kind: 'text', index: 0, text: answer } as const];
    const stopReason = Array.isReadonlyArrayNonEmpty(toolUses) ? 'tool_use' : 'end_turn';
    return Channel.fromIterable<Chunk<'turn.step'>, TurnStepResult>({
        *[Symbol.iterator]() {
            yield* text;
            yield* toolUses.flatMap(
                ({ name, input }, at) =>
                    [
                        { kind: 'tool', index: text.length + at, id: `toolu_${SecureRandom.uuidV7Unsafe().replaceAll('-', '')}`, name },
                        { kind: 'input', index: text.length + at, json: JSON.stringify(input ?? {}) },
                    ] as const,
            );
            yield { kind: 'stop', stopReason, usage: null } as const;
            return { turnId: e.turnId, index: e.index, answer, toolUses, stopReason, usage: null };
        },
    });
};
const streamTurnStep = <R, E>(
    e: Frozen<Args<'turn.step'>>,
    next: ((input: Frozen<Args<'turn.step'>>) => HookStream<Chunk<'turn.step'>, EventResult<'turn.step'>>) & Pick<StreamNext<'turn.step'>, Meta | 'event'>,
    hook: TurnStepHook<R>,
    runtime: ManagedRuntime.ManagedRuntime<R | Provided, E>,
): AsyncGenerator<Chunk<'turn.step'>, EventResult<'turn.step'>> => {
    const onward = Object.assign(
        attachNextMeta((input: Frozen<Args<'turn.step'>>) => Channel.fromAsyncIterable(next(input), (cause) => (Cause.isUnknownError(cause) ? cause : new Cause.UnknownError(cause, `${next.event} next failed`))), next),
        { reply: (result: Pick<TurnStepResult, 'answer' | 'toolUses'>) => buildTurnStepReply(e, result) },
    );
    const scope = Scope.makeUnsafe();
    const close = Scope.close(scope, Exit.void);
    const pulled = Channel.mapError(hook(e, onward), (error) => (Cause.isUnknownError(error) ? error : new Cause.UnknownError(error, `${next.event} hook failed`)));
    const read = Channel.toPullScoped(pulled, scope).pipe(
        Effect.cached,
        Effect.runSync,
        Effect.flatten,
        Effect.map((value): IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>> => ({ done: false, value })),
        Pull.catchDone((value) => Effect.succeed<IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>>>({ done: true, value })),
        Effect.onExit((exit) => (Exit.isSuccess(exit) && exit.value.done !== true ? Effect.void : close)),
    );
    const generator: AsyncGenerator<Chunk<'turn.step'>, EventResult<'turn.step'>> = {
        next: () => settle(runtime, read, next.signal),
        return: (value) => Promise.all([Effect.runPromise(close), value]).then(([, held]) => ({ done: true, value: held })),
        throw: (error: unknown) => Effect.runPromise(Effect.andThen(close, Effect.die(error))),
        [Symbol.asyncIterator]: () => generator,
        [Symbol.asyncDispose]: () => Effect.runPromise(close),
    };
    return generator;
};
const dedupeStopBlock =
    <E extends { readonly stop_hook_active: boolean; readonly agent_id?: string }, A extends { readonly block?: string }, P extends (input: E) => Effect.Effect<A, PlatformError.PlatformError>, R>(
        hook: (e: E, next: P) => Effect.Effect<A, Failure, R>,
        blocked: Ref.Ref<HashSet.HashSet<readonly [string | undefined, string]>>,
    ) =>
    (e: E, next: P): Effect.Effect<A, Failure, R> =>
        e.stop_hook_active
            ? next(e)
            : Effect.gen(function* () {
                  const result = yield* hook(e, next);
                  const { block } = result;
                  const fresh = block === undefined || (yield* Ref.modify(blocked, (held) => [!HashSet.has(held, [e.agent_id, block]), HashSet.add(held, [e.agent_id, block])] as const));
                  return fresh ? result : yield* next(e);
              });
const guardStopHooks = <M extends { readonly hooks?: Mod<R>['hooks'] }, R>(item: M, blocked: Ref.Ref<HashSet.HashSet<readonly [string | undefined, string]>>): M =>
    item.hooks === undefined
        ? item
        : {
              ...item,
              hooks: Struct.evolve(item.hooks, {
                  'classic.Stop': (hook) => (hook === undefined ? undefined : dedupeStopBlock(hook, blocked)),
                  'classic.SubagentStop': (hook) => (hook === undefined ? undefined : dedupeStopBlock(hook, blocked)),
              }),
          };
const compileTool = <R>({ input, run, ...spec }: ToolEntry<R>): CompiledTool<R> => {
    const decode = Schema.decodeUnknownEffect(input);
    return {
        spec: { ...spec, inputSchema: AiTool.getJsonSchemaFromSchema(input) },
        run: (e, next) => Effect.flatMap(decode(Struct.omit(e, ['tool', 'tool_use_id', 'agentId', 'consent', 'requestMeta'])), (decoded) => run(decoded, e, next)),
    };
};
const findDeclared = <A>(named: Record.ReadonlyRecord<string, string>, declarations: Record.ReadonlyRecord<string, A>, full: string) =>
    Option.flatMap(
        Record.findFirst(named, (name) => name === full),
        ([key]) => Option.map(Record.get(declarations, key), (declaration) => [key, declaration] as const),
    );
const createDeclaredRoutes = <R>(tools: Record.ReadonlyRecord<string, CompiledTool<R>>, agents: Record.ReadonlyRecord<string, AgentSpec>) => ({
    toolRun: Effect.fnUntraced(function* (e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) {
        const { plugin } = yield* Engine;
        const found = findDeclared(plugin.tools, tools, e.tool);
        if (Option.isNone(found)) {
            return yield* next(e);
        }
        const [key, tool] = found.value;
        return yield* Effect.catchCause(tool.run(e, next), (cause) => {
            const squashed = Cause.squash(cause);
            return Effect.as(Effect.logWarning('tool failed', cause).pipe(Effect.annotateLogs({ tool: key })), { deny: `${key}: ${Error.isError(squashed) ? squashed.message : Formatter.format(squashed)}` });
        });
    }),
    agentOffer: Effect.fnUntraced(function* (e: Frozen<Args<'agent.offer'>>, next: Proceed<'agent.offer'>) {
        const { plugin } = yield* Engine;
        const found = findDeclared(plugin.agents, agents, e.agent);
        if (Option.isNone(found)) {
            return yield* next(e);
        }
        const [, { isOffered }] = found.value;
        return isOffered || next.origin.plugin === plugin.name ? yield* next(e) : { isOffered: false };
    }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

function startRuntime<R, S>($: EngineInterface, state: MountState<R, S>): Live<R, S> {
    return Option.getOrElse(MutableRef.get(state.live), () => {
        const turns = HashSet.empty<Option.Option<string>>().pipe(SubscriptionRef.make, Effect.runSync);
        const bandRows = state.band === undefined ? Option.none() : Option.some(Ref.makeUnsafe<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>({}));
        const ui = makeUi($, {
            ...(state.render === undefined ? {} : { render: state.render }),
            ...(state.band === undefined || Option.isNone(bandRows) ? {} : { band: { ...state.band, rows: bandRows.value } }),
            observedTheme: state.observedTheme,
            run: (effect) => Option.match(MutableRef.get(state.live), { onNone: () => startRuntime($, state).runtime, onSome: Struct.get('runtime') }).runPromise(effect),
        });
        const toolSpecs = Record.map(state.tools, Struct.get('spec'));
        const made = ui.follow.pipe(Layer.provideMerge(state.layer), Layer.provideMerge(Layer.mergeAll(Layer.effect(Engine, makeEngine($, turns, bandRows, toolSpecs, state.agents)), Ledger.layer, Layer.succeed(Ui)(ui.service))), Layer.provideMerge(makePlatform($)), ManagedRuntime.make);
        const entry: Live<R, S> = { runtime: made, ui, turns };
        MutableRef.set(state.live, Option.some(entry));
        made.runPromise(Effect.void)
            .catch(() => {
                MutableRef.compareAndSet(state.live, Option.some(entry), Option.none());
                return made.dispose();
            })
            .catch(Function.constVoid);
        return entry;
    });
}

function serveHook<R, S, N extends NonStreamingEvent>($: EngineInterface, state: MountState<R, S>, e: Frozen<Args<N>>, next: RawNext<N>, tables: readonly { readonly [K in N]?: Hook<K, R | Provided> | undefined }[] = state.tables) {
    return settle(startRuntime($, state).runtime, dispatch(tables, e, next), next.signal);
}

function drawBandHook<R, S>($: EngineInterface, state: MountState<R, S>, e: Frozen<RenderInput<'AbovePrompt'>>, next: RenderNext<'AbovePrompt'>) {
    const active = MutableRef.get(state.live);
    if (Option.isNone(active)) {
        return next(e);
    }
    return settle(active.value.runtime, active.value.ui.drawBand($.ui.resolve(e), e, next), next.signal);
}

function logHookFailure<E>($: EngineInterface, e: E, next: Caught & Pick<Next, 'event' | 'signal'>) {
    const subject = Predicate.hasProperty(e, 'tool') && Predicate.isString(e.tool) ? `${next.event}:${e.tool}` : next.event;
    if (!next.signal.aborted) {
        $.ui.log([`${subject} hook failed`, next.error.kind, next.error.message].filter(Predicate.isString).join(': '), { to: 'debug' });
    }
}

function recoverHook<E, R>($: EngineInterface, e: E, next: ((e: E) => R) & Caught & Pick<Next, 'event' | 'signal'>) {
    logHookFailure($, e, next);
    return next(e);
}

function registerHooks<R, S>(on: On, state: MountState<R, S>) {
    const registrations = {
        'session.start': () => {
            on('session.start', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.end': () => {
            on('session.end', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.compact': () => {
            on('session.compact', { messages: {} }, ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.receive': () => {
            on('session.receive', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.stop': () => {
            on('session.stop', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.attach': () => {
            on('session.attach', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.detach': () => {
            on('session.detach', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.state': () => {
            on('session.state', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'plugin.register': () => {
            on('plugin.register', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'turn.start': () => {
            on('turn.start', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'turn.complete': () => {
            on('turn.complete', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'agent.register': () => {
            on('agent.register', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serveHook($, state, e, next))).catch(recoverHook);
        },
        'agent.offer': () => {
            on('agent.offer', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'agent.spawn': () => {
            on('agent.spawn', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'agent.report': () => {
            on('agent.report', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'tool.describe': () => {
            on('tool.describe', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'tool.offer': () => {
            on('tool.offer', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'tool.check': () => {
            on('tool.check', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'tool.judge': () => {
            on('tool.judge', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'tool.call': () => {
            on('tool.call', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serveHook($, state, e, next))).catch(recoverHook);
        },
        'prompt.submit': () => {
            on('prompt.submit', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.section': () => {
            on('prompt.section', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.context': () => {
            on('prompt.context', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.attachment': () => {
            on('prompt.attachment', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.edit': () => {
            on('prompt.edit', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.change': () => {
            on('prompt.change', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.compose': () => {
            on('prompt.compose', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.fill': () => {
            on('prompt.fill', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.paint': () => {
            on('prompt.paint', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'prompt.suggest': () => {
            on('prompt.suggest', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'skill.prompt': () => {
            on('skill.prompt', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.press': () => {
            on('ui.press', { plugin: '*' }, ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.input': () => {
            on('ui.input', { plugin: '*' }, ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.select': () => {
            on('ui.select', { plugin: '*' }, ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.focus': () => {
            on('ui.focus', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.scroll': () => {
            on('ui.scroll', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.tip': () => {
            on('ui.tip', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.offer': () => {
            on('ui.offer', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.message': () => {
            on('ui.message', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'ui.fault': () => {
            on('ui.fault', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'classic.Stop': () => {
            on('classic.Stop', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'classic.SubagentStop': () => {
            on('classic.SubagentStop', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'classic.Notification': () => {
            on('classic.Notification', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'classic.StopFailure': () => {
            on('classic.StopFailure', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'classic.PostCompact': () => {
            on('classic.PostCompact', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
    } satisfies Record<Exclude<keyof NonNullable<Mod['hooks']>, 'turn.step'>, () => void>;
    Record.keys(registrations)
        .filter((event) => state.tables.some((table) => table[event] !== undefined))
        .forEach((event) => {
            registrations[event]();
        });
}

function mount<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>>(on: On, mod: Mod<A, S, T>): void;
function mount<A = never, B = never, S = never, T extends ToolsFor<A | B> = ToolsFor<A | B>, T2 extends ToolsFor<A | B> = ToolsFor<A | B>>(on: On, mod: FirstMod<A, B, S, T>, second: ExtraMod<A, B, T2>): void;
function mount<A = never, B = never, C = never, S = never, T extends ToolsFor<A | B | C> = ToolsFor<A | B | C>, T2 extends ToolsFor<A | B | C> = ToolsFor<A | B | C>, T3 extends ToolsFor<A | B | C> = ToolsFor<A | B | C>>(
    on: On,
    mod: FirstMod<A, B | C, S, T>,
    second: ExtraMod<A | C, B, T2>,
    third: ExtraMod<A | B, C, T3>,
): void;
function mount<A = never, B = never, C = never, D = never, S = never, T extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>, T2 extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>, T3 extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>, T4 extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>>(
    on: On,
    mod: FirstMod<A, B | C | D, S, T>,
    second: ExtraMod<A | C | D, B, T2>,
    third: ExtraMod<A | B | D, C, T3>,
    fourth: ExtraMod<A | B | C, D, T4>,
): void;
function mount<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2; readonly band?: never; readonly render?: never })[]
): void;
function mount<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2; readonly band?: never; readonly render?: never })[]
): void {
    const blocked = Ref.makeUnsafe(HashSet.empty<readonly [string | undefined, string]>());
    const combined = Mod.combine(guardStopHooks(mod, blocked), ...mods.map((extra) => guardStopHooks(extra, blocked)));
    const disposeLive = Effect.fnUntraced(function* () {
        yield* Ref.set(blocked, HashSet.empty());
        const prior = MutableRef.getAndSet(state.live, Option.none());
        if (Option.isSome(prior)) {
            yield* prior.value.runtime.disposeEffect;
        }
    });
    const state: MountState<Layer.Success<L | L2>, S> = {
        layer: combined.layer,
        tables: [
            {
                'session.start': (e, next) => next(e),
                'session.end': (e, next) => Effect.ensuring(next(e), disposeLive()),
                'session.compact': (e, next) =>
                    Effect.tap(next(e), (result) => {
                        const active = MutableRef.get(state.live);
                        return Option.isSome(active) && e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined ? active.value.ui.compact : Effect.void;
                    }),
                'turn.start': (e, next) => {
                    const active = MutableRef.get(state.live);
                    const track = Option.isSome(active) ? SubscriptionRef.update(active.value.turns, HashSet.add(Option.fromUndefinedOr(e.agentId))) : Effect.void;
                    return Effect.andThen(track, next(e));
                },
                'turn.complete': (e, next) => {
                    const active = MutableRef.get(state.live);
                    const track = Option.isSome(active) ? SubscriptionRef.update(active.value.turns, HashSet.remove(Option.fromUndefinedOr(e.agentId))) : Effect.void;
                    return Effect.andThen(track, next(e));
                },
            },
            Struct.omit(combined.hooks, ['turn.step']),
        ],
        tools: Record.map(combined.tools ?? {}, (tool) => compileTool<Layer.Success<L | L2> | Provided>(tool)),
        agents: combined.agents ?? {},
        live: MutableRef.make(Option.none()),
        observedTheme: Ref.makeUnsafe<ThemeObservation>([0, Option.none()]),
        ...(combined.render === undefined ? {} : { render: combined.render }),
        ...(combined.band === undefined ? {} : { band: combined.band }),
    };
    const routes = createDeclaredRoutes(state.tools, state.agents);
    registerHooks(on, state);
    on('theme.*', ($, e, next) => {
        const { plugin } = next.origin;
        return plugin === $.plugin.name
            ? next(e)
            : next(e).then((answer) =>
                  answer.deny === undefined
                      ? Effect.runSync(
                            Effect.as(
                                Ref.update(state.observedTheme, ([rev]) => [rev + 1, next.is('theme.set', e) ? Option.some({ plugin, attributes: e }) : Option.none()] as const),
                                answer,
                            ),
                        )
                      : answer,
              );
    }).catch(recoverHook);
    const turnStep = combined.hooks['turn.step'];
    if (turnStep !== undefined) {
        // @effect-diagnostics-next-line asyncFunction:off
        on('turn.step', async function* ($, e, next) {
            return yield* streamTurnStep(e, next, turnStep, startRuntime($, state).runtime);
        });
    }
    if (!Record.isEmptyReadonlyRecord(state.tools)) {
        const toolMatcher = { tool: new RegExp(`^(?:mcp__(?:(?!__)[^])+__)?(?:${Record.keys(state.tools).map(RegExp.escape).join('|')})$`, 'u') };
        on('tool.run', toolMatcher, ($, e, next) => serveHook($, state, e, next, [{ 'tool.run': routes.toolRun }])).catch(($, e, next) => {
            if (next.called) {
                return recoverHook($, e, next);
            }
            logHookFailure($, e, next);
            return { deny: `${e.tool} hook failed: ${next.error.kind}` };
        });
    }
    if (!Record.isEmptyReadonlyRecord(state.agents)) {
        const agentMatcher = { agent: new RegExp(`^(?:[^:]+:)?(?:${Record.keys(state.agents).map(RegExp.escape).join('|')})$`, 'u') };
        on('agent.offer', agentMatcher, ($, e, next) => serveHook($, state, e, next, [{ 'agent.offer': routes.agentOffer }])).catch(($, e, next) => {
            if (next.called) {
                return recoverHook($, e, next);
            }
            logHookFailure($, e, next);
            return { isOffered: false };
        });
    }
    const renderComponents = state.render === undefined ? [] : Struct.keys(Struct.omit(state.render, ['state'])).filter((component) => state.render?.[component] !== undefined);
    if (Array.isReadonlyArrayNonEmpty(renderComponents)) {
        on('ui.render', { component: renderComponents }, ($, e, next) => {
            const active = startRuntime($, state);
            return settle(active.runtime, active.ui.draw($.ui.resolve(e), e, next), next.signal);
        }).catch(recoverHook);
    }
    const backdrop = state.render?.Backdrop;
    if (backdrop !== undefined && Record.values(backdrop).some((scene) => scene.pointer !== undefined)) {
        on('ui.pointer', (_, e, next) => {
            const active = MutableRef.get(state.live);
            return Option.isNone(active) ? next(e) : settle(active.value.runtime, active.value.ui.pointer(e, next), next.signal);
        }).catch(recoverHook);
    }
    const panes = state.render?.Pane;
    if (panes !== undefined && Record.values(panes).some((pane) => pane.closes !== undefined)) {
        on('ui.close', ($, e, next) => {
            if (panes[e.id]?.closes === undefined) {
                return next(e);
            }
            const active = startRuntime($, state);
            return settle(active.runtime, active.ui.closePane(e, next), next.signal);
        }).catch(recoverHook);
    }
    if (state.band !== undefined) {
        on('ui.render', { component: 'AbovePrompt' }, ($, e, next) => drawBandHook($, state, e, next)).catch(recoverHook);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
