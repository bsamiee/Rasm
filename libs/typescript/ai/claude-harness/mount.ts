import type { Args, Caught, Chunk, EngineInterface, EventResult, Frozen, HookStream, Next, On, StreamNext, ToolSpec, TurnStepInput, TurnStepResult } from 'claude-code';
import { Array, Cause, Channel, Effect, Exit, Formatter, Function, HashSet, Layer, ManagedRuntime, MutableRef, Option, type PlatformError, Predicate, Pull, Record, Ref, Schema, Scope, Struct, SubscriptionRef } from 'effect';
import { Tool } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { Engine } from '#/engine';
import { call } from '#/host/call';
import { makeEngine } from '#/host/engine';
import { Hooks } from '#/host/hooks';
import { makePlatform } from '#/host/platform';
import { makeUi } from '#/host/ui';
import { Mod } from '#/mod';
import { Ledger } from '#/session/ledger';
import { Ui } from '#/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type RawNext<N extends Hooks['NonStreamingEvent']> = ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, Hooks['Meta'] | 'event'>;
type Proceed<N extends Hooks['NonStreamingEvent']> = Hooks<N>['Proceed'];
type Hook<N extends Hooks['NonStreamingEvent'], R> = Hooks<N, R>['Hook'];
type CompiledTool<R> = { readonly spec: Omit<ToolSpec, 'name'>; readonly run: (e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<EventResult<'tool.run'>, Hooks['Failure'], R> };
type ToolEntry<R> = Omit<ToolSpec, 'name' | 'inputSchema'> & { readonly input: Schema.Decoder<unknown, R>; run(input: unknown, e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>): Effect.Effect<EventResult<'tool.run'>, Hooks['Failure'], R> };
type ToolsFor<A> = Hooks<Hooks['NonStreamingEvent'], A>['ToolsFor'];
type FirstMod<A, Extra, S, T extends ToolsFor<A | Extra>> = Hooks<Hooks['NonStreamingEvent'], A, Extra, S, T>['FirstMod'];
type ExtraMod<R, B = never, T extends ToolsFor<R | B> = ToolsFor<R | B>> = Hooks<Hooks['NonStreamingEvent'], R, B, never, T>['ExtraMod'];
type ThemeObservation = makeUi['ThemeObservation'];
type Live<R, S> = { readonly runtime: ManagedRuntime.ManagedRuntime<R | Hooks['Provided'], Hooks['Failure']>; readonly ui: makeUi<S, R | Hooks['Provided']>['Instance']; readonly turns: SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>> };
type MountState<R, S> = {
    readonly layer: Layer.Layer<R, Hooks['Failure'], Hooks['Provided']>;
    readonly tables: readonly Hooks<Hooks['NonStreamingEvent'], R | Hooks['Provided']>['HookTable'][];
    readonly tools: Record.ReadonlyRecord<string, CompiledTool<R | Hooks['Provided']>>;
    readonly agents: Record.ReadonlyRecord<string, Hooks['AgentDefinition']>;
    readonly live: MutableRef.MutableRef<Option.Option<Live<R, S>>>;
    readonly observedTheme: MutableRef.MutableRef<ThemeObservation>;
    readonly render?: makeUi<S, R | Hooks['Provided']>['Render'];
    readonly band?: NonNullable<Mod<R, S>['band']>;
};

// --- [MODELS] --------------------------------------------------------------------------

const encodeJson = Schema.encodeUnknownOption(Schema.fromJsonString(Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const runWhen = (enabled: boolean, action: () => unknown): void => {
    (enabled ? action : Function.constVoid)();
};
const recordTheme = (observedTheme: MutableRef.MutableRef<ThemeObservation>, observed: ThemeObservation[1]) => MutableRef.update(observedTheme, ([revision]): ThemeObservation => [revision + 1, observed]);
const settle = <A, E, R, X>(runtime: ManagedRuntime.ManagedRuntime<R, X>, effect: Effect.Effect<A, E, R>, signal: AbortSignal): Promise<A> =>
    runtime.runPromise(effect, { signal }).catch((error: unknown) => {
        signal.throwIfAborted();
        throw error;
    });
const dispatch = <N extends Hooks['NonStreamingEvent'], R>(tables: readonly { readonly [K in N]?: Hook<K, R> | undefined }[], e: Frozen<Args<N>>, next: RawNext<N>): Effect.Effect<EventResult<N>, PlatformError.PlatformError, R> => {
    const toPlatformError = Hooks.toPlatformError(next.event);
    const initial: Proceed<N> = Hooks.attachNextMeta((input: Frozen<Args<N>>) => call(next.event, 'next', () => next(input)), next);
    const active = tables.flatMap((table) => Array.fromNullishOr(table[next.event]));
    return Effect.flatMap(Effect.context<R>(), (context) => active.reduceRight<Proceed<N>>((onward, hook) => Hooks.attachNextMeta((input: Frozen<Args<N>>) => hook(input, onward).pipe(Effect.provideContext(context), Effect.mapError(toPlatformError)), next), initial)(e));
};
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
                        { kind: 'input', index: text.length + at, json: Option.getOrElse(encodeJson(input ?? {}), () => '{}') },
                    ] as const,
            );
            yield { kind: 'stop', stopReason, usage: null } as const;
            return { turnId: e.turnId, index: e.index, answer, toolUses, stopReason, usage: null };
        },
    });
};
const streamTurnStep = <R, E>(
    e: Frozen<Args<'turn.step'>>,
    next: ((input: Frozen<Args<'turn.step'>>) => HookStream<Chunk<'turn.step'>, EventResult<'turn.step'>>) & Pick<StreamNext<'turn.step'>, Hooks['Meta'] | 'event'>,
    hook: Hooks<Hooks['NonStreamingEvent'], R | Hooks['Provided']>['TurnStepHook'],
    runtime: ManagedRuntime.ManagedRuntime<R | Hooks['Provided'], E>,
): AsyncGenerator<Chunk<'turn.step'>, EventResult<'turn.step'>> => {
    const onward = Object.assign(
        Hooks.attachNextMeta((input: Frozen<Args<'turn.step'>>) => Channel.fromAsyncIterable(next(input), (cause) => (Cause.isUnknownError(cause) ? cause : new Cause.UnknownError(cause, `${next.event} next failed`))), next),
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
        Effect.onExit((exit) => Effect.when(close, Effect.succeed(Exit.isFailure(exit) || exit.value.done === true))),
    );
    const generator: AsyncGenerator<Chunk<'turn.step'>, EventResult<'turn.step'>> = {
        next: () => settle(runtime, read, next.signal),
        return: (value) => Promise.all([Effect.runPromise(close), value]).then(([, held]) => ({ done: true, value: held })),
        throw: (error: unknown) => close.pipe(Effect.andThen(Effect.die(error)), Effect.runPromise),
        [Symbol.asyncIterator]: () => generator,
        [Symbol.asyncDispose]: () => Effect.runPromise(close),
    };
    return generator;
};
const dedupeStopBlock =
    <E extends { readonly stop_hook_active: boolean; readonly agent_id?: string }, A extends { readonly block?: string }, P extends (input: E) => Effect.Effect<A, PlatformError.PlatformError>, R>(
        hook: (e: E, next: P) => Effect.Effect<A, Hooks['Failure'], R>,
        blocked: Ref.Ref<HashSet.HashSet<readonly [string | undefined, string]>>,
    ) =>
    (e: E, next: P): Effect.Effect<A, Hooks['Failure'], R> =>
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
        spec: { ...spec, inputSchema: Tool.getJsonSchemaFromSchema(input) },
        run: (e, next) => Effect.flatMap(decode(Struct.omit(e, ['tool', 'tool_use_id', 'agentId', 'requestMeta'])), (decoded) => run(decoded, e, next)),
    };
};
const findDeclared = <A>(named: Record.ReadonlyRecord<string, string>, declarations: Record.ReadonlyRecord<string, A>, full: string) =>
    Option.flatMap(
        Record.findFirst(named, (name) => name === full),
        ([key]) => Option.map(Record.get(declarations, key), (declaration) => [key, declaration] as const),
    );
const createDeclaredRoutes = <R>(tools: Record.ReadonlyRecord<string, CompiledTool<R>>, agents: Record.ReadonlyRecord<string, Hooks['AgentDefinition']>) => ({
    toolRun: Effect.fnUntraced(function* (e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) {
        const { plugin } = yield* Engine;
        return yield* Option.match(findDeclared(plugin.tools, tools, e.tool), {
            onNone: () => next(e),
            onSome: ([key, tool]) =>
                Effect.catchCause(tool.run(e, next), (cause) => {
                    const squashed = Cause.squash(cause);
                    return Effect.as(Effect.logWarning('tool failed', cause).pipe(Effect.annotateLogs({ tool: key })), { deny: `${key}: ${Error.isError(squashed) ? squashed.message : Formatter.format(squashed)}` });
                }),
        });
    }),
    agentOffer: Effect.fnUntraced(function* (e: Frozen<Args<'agent.offer'>>, next: Proceed<'agent.offer'>) {
        const { plugin } = yield* Engine;
        return yield* Option.match(findDeclared(plugin.agents, agents, e.agent), {
            onNone: () => next(e),
            onSome: ([, { isOffered }]) => (isOffered || next.origin.plugin === plugin.name ? next(e) : Effect.succeed({ isOffered: false })),
        });
    }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

function startRuntime<R, S>($: EngineInterface, state: MountState<R, S>): Live<R, S> {
    return Option.getOrElse(state.live.current, () => {
        const turns = HashSet.empty<Option.Option<string>>().pipe(SubscriptionRef.make, Effect.runSync);
        const bandRows = Option.map(Option.fromUndefinedOr(state.band), () => Ref.makeUnsafe<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>({}));
        const ui = makeUi($, {
            ...(state.render === undefined ? {} : { render: state.render }),
            ...Option.match(Option.all([Option.fromUndefinedOr(state.band), bandRows]), { onNone: () => ({}), onSome: ([band, rows]) => ({ band: { ...band, rows } }) }),
            observedTheme: state.observedTheme,
            run: (effect) => startRuntime($, state).runtime.runPromise(effect),
        });
        const toolSpecs = Record.map(state.tools, Struct.get('spec'));
        const made = ui.follow.pipe(Layer.provideMerge(state.layer), Layer.provideMerge(Layer.mergeAll(Layer.effect(Engine, makeEngine($, { turns, band: bandRows, tools: toolSpecs, agents: state.agents })), Ledger.layer, Layer.succeed(Ui)(ui.service))), Layer.provideMerge(makePlatform($)), ManagedRuntime.make);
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

function serveHook<R, S, N extends Hooks['NonStreamingEvent']>($: EngineInterface, state: MountState<R, S>, e: Frozen<Args<N>>, next: RawNext<N>, tables: readonly { readonly [K in N]?: Hook<K, R | Hooks['Provided']> | undefined }[] = state.tables) {
    return settle(startRuntime($, state).runtime, dispatch(tables, e, next), next.signal);
}

function logHookFailure<E>($: EngineInterface, e: E, next: Caught & Pick<Next, 'event' | 'signal'>): void {
    const subject = Predicate.hasProperty(e, 'tool') && Predicate.isString(e.tool) ? `${next.event}:${e.tool}` : next.event;
    runWhen(!next.signal.aborted, () => $.ui.log([`${subject} hook failed`, next.error.kind, next.error.message].filter(Predicate.isString).join(': '), { to: 'debug' }));
}

function recoverHook<E, R>($: EngineInterface, e: E, next: ((e: E) => R) & Caught & Pick<Next, 'event' | 'signal'>) {
    logHookFailure($, e, next);
    return next(e);
}

function failHook<E, R>($: EngineInterface, e: E, next: ((e: E) => Promise<R>) & Caught & Pick<Next, 'event' | 'signal'>, fallback: R): Promise<R> {
    logHookFailure($, e, next);
    return next.called ? next(e) : Promise.resolve(fallback);
}

function registerHooks<R, S>(on: On, state: MountState<R, S>) {
    const registrations = {
        'session.start': () => {
            on('session.start', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'session.end': () => {
            on('session.end', ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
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
        'session.compact': () => {
            on('session.compact', { messages: {} }, ($, e, next) => serveHook($, state, e, next)).catch(recoverHook);
        },
        'agent.register': () => {
            on('agent.register', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serveHook($, state, e, next))).catch(recoverHook);
        },
        'tool.call': () => {
            on('tool.call', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serveHook($, state, e, next))).catch(recoverHook);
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
function mount<L extends Hooks['LayerInput'] = Layer.Layer<never>, L2 extends Hooks['LayerInput'] = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): void;
function mount<L extends Hooks['LayerInput'] = Layer.Layer<never>, L2 extends Hooks['LayerInput'] = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): void {
    const blocked = Ref.makeUnsafe(HashSet.empty<readonly [string | undefined, string]>());
    const combined = Mod.combine(guardStopHooks(mod, blocked), ...mods.map((extra) => guardStopHooks(extra, blocked)));
    const disposeLive = blocked.pipe(
        Ref.set(HashSet.empty()),
        Effect.andThen(
            Effect.suspend(() =>
                state.live.pipe(
                    MutableRef.getAndSet(Option.none()),
                    Option.map(({ runtime }) => runtime.disposeEffect),
                    Effect.transposeOption,
                ),
            ),
        ),
    );
    const updateTurns = (change: (agent: Option.Option<string>) => (held: HashSet.HashSet<Option.Option<string>>) => HashSet.HashSet<Option.Option<string>>, agentId: string | undefined) =>
        state.live.pipe(
            MutableRef.get,
            Option.map(({ turns }) => SubscriptionRef.update(turns, change(Option.fromUndefinedOr(agentId)))),
            Effect.transposeOption,
        );
    const state: MountState<Layer.Success<L | L2>, S> = {
        layer: combined.layer,
        tables: [
            {
                'session.start': (e, next) => next(e),
                'session.end': (e, next) => Effect.ensuring(next(e), disposeLive),
                'session.compact': (e, next) =>
                    Effect.tap(next(e), (result) =>
                        state.live.pipe(
                            MutableRef.get,
                            Option.filter(() => e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined),
                            Option.map(({ ui }) => ui.compact),
                            Effect.transposeOption,
                        ),
                    ),
                'turn.start': (e, next) => Effect.andThen(updateTurns(HashSet.add, e.agentId), next(e)),
                'turn.complete': (e, next) => Effect.andThen(updateTurns(HashSet.remove, e.agentId), next(e)),
            },
            Struct.omit(combined.hooks, ['turn.step']),
        ],
        tools: Record.map(combined.tools ?? {}, (tool) => compileTool<Layer.Success<L | L2> | Hooks['Provided']>(tool)),
        agents: combined.agents ?? {},
        live: MutableRef.make(Option.none()),
        observedTheme: MutableRef.make<ThemeObservation>([0, Option.none()]),
        ...(combined.render === undefined ? {} : { render: combined.render }),
        ...(combined.band === undefined ? {} : { band: combined.band }),
    };
    const routes = createDeclaredRoutes(state.tools, state.agents);
    registerHooks(on, state);
    on('theme.*', ($, e, next) => {
        const { plugin } = next.origin;
        const observed = next.is('theme.set', e) ? Option.some({ plugin, attributes: e }) : Option.none();
        return plugin === $.plugin.name
            ? next(e)
            : next(e).then((answer) => {
                  runWhen(answer.deny === undefined, () => recordTheme(state.observedTheme, observed));
                  return answer;
              });
    }).catch(recoverHook);
    Option.match(Option.fromUndefinedOr(combined.hooks['turn.step']), {
        onNone: Function.constVoid,
        onSome: (turnStep) => {
            // @effect-diagnostics-next-line asyncFunction:off
            on('turn.step', async function* ($, e, next) {
                return yield* streamTurnStep(e, next, turnStep, startRuntime($, state).runtime);
            });
        },
    });
    runWhen(!Record.isEmptyReadonlyRecord(state.tools), () => {
        on('tool.run', { tool: new RegExp(`^(?:mcp__(?:(?!__)[^])+__)?(?:${Record.keys(state.tools).map(RegExp.escape).join('|')})$`, 'u') }, ($, e, next) => serveHook($, state, e, next, [{ 'tool.run': routes.toolRun }])).catch(($, e, next) =>
            failHook($, e, next, { deny: `${e.tool} hook failed: ${next.error.kind}` }),
        );
    });
    runWhen(!Record.isEmptyReadonlyRecord(state.agents), () => {
        on('agent.offer', { agent: new RegExp(`^(?:[^:]+:)?(?:${Record.keys(state.agents).map(RegExp.escape).join('|')})$`, 'u') }, ($, e, next) => serveHook($, state, e, next, [{ 'agent.offer': routes.agentOffer }])).catch(($, e, next) => failHook($, e, next, { isOffered: false }));
    });
    const renderComponents = state.render === undefined ? [] : Struct.keys(Struct.omit(state.render, ['state'])).filter((component) => state.render?.[component] !== undefined);
    runWhen(Array.isReadonlyArrayNonEmpty(renderComponents), () => {
        on('ui.render', { component: renderComponents }, ($, e, next) => {
            const active = startRuntime($, state);
            return settle(active.runtime, active.ui.draw($.ui.resolve(e), e, next), next.signal);
        }).catch(recoverHook);
    });
    runWhen(state.render?.Backdrop !== undefined && Record.values(state.render.Backdrop).some((scene) => scene.pointer !== undefined), () => {
        on('ui.pointer', (_, e, next) => state.live.pipe(MutableRef.get, Option.match({ onNone: () => next(e), onSome: ({ runtime, ui }) => settle(runtime, ui.pointer(e, next), next.signal) }))).catch(recoverHook);
    });
    const panes = state.render?.Pane;
    runWhen(panes !== undefined && Record.values(panes).some((pane) => pane.closes !== undefined), () => {
        on('ui.close', ($, e, next) => {
            const active = panes?.[e.id]?.closes === undefined ? undefined : startRuntime($, state);
            return active === undefined ? next(e) : settle(active.runtime, active.ui.closePane(e, next), next.signal);
        }).catch(recoverHook);
    });
    runWhen(state.band !== undefined, () => {
        on('ui.render', { component: 'AbovePrompt' }, ($, e, next) => state.live.pipe(MutableRef.get, Option.match({ onNone: () => next(e), onSome: ({ runtime, ui }) => settle(runtime, ui.drawBand($.ui.resolve(e), e, next), next.signal) }))).catch(recoverHook);
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
