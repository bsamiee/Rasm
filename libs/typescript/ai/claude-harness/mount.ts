import type { Args, Caught, Chunk, CommandSpec, EngineInterface, EventName, EventResult, Frozen, Matcher, Next, On, PluginOptions, StreamingEventName, StreamNext, ToolCallResult, ToolSpec, TurnCompleteReason, TurnStepResult } from 'claude-code';
import { Array, Cause, Channel, type Context, Deferred, Effect, Exit, FiberSet, Formatter, Function, HashSet, Layer, ManagedRuntime, MutableRef, Option, Predicate, Pull, Record, Ref, Schema, Scope, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import { Tool } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { HarnessError } from '#/errors';
import { HostCall } from '#/host/call';
import { makeEngine } from '#/host/engine';
import { makeModel } from '#/host/model';
import { makePlatform } from '#/host/platform';
import { makeStore } from '#/host/store';
import { makeUi } from '#/host/ui';
import { Engine } from '#/session/engine';
import { Ledger } from '#/session/ledger';
import { Model } from '#/session/model';
import { Store } from '#/session/store';
import { Ui } from '#/session/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Provided = Layer.Success<ReturnType<typeof makePlatform>> | Engine | Model | Store | Ui | Ledger;
type Failure = Error | { readonly _tag: string };
type Meta = 'budget' | 'signal' | 'origin';
type NonStreamingEvent = Exclude<EventName, StreamingEventName>;
type HookEventName =
    | 'session.start'
    | 'session.end'
    | 'session.compact'
    | 'session.load'
    | 'session.append'
    | 'session.send'
    | 'session.receive'
    | 'session.stop'
    | 'session.attach'
    | 'session.detach'
    | 'session.state'
    | 'session.measure'
    | 'plugin.register'
    | 'command.run'
    | 'command.describe'
    | 'config.describe'
    | 'config.set'
    | 'turn.start'
    | 'turn.complete'
    | 'model.complete'
    | 'model.fork'
    | 'agent.register'
    | 'agent.offer'
    | 'agent.spawn'
    | 'agent.report'
    | 'tool.describe'
    | 'tool.offer'
    | 'tool.check'
    | 'tool.judge'
    | 'tool.call'
    | 'skill.prompt'
    | 'prompt.autocomplete'
    | 'prompt.submit'
    | 'prompt.mention'
    | 'prompt.section'
    | 'prompt.context'
    | 'prompt.attachment'
    | 'prompt.edit'
    | 'prompt.change'
    | 'prompt.compose'
    | 'prompt.fill'
    | 'prompt.paint'
    | 'prompt.suggest'
    | 'ui.press'
    | 'ui.input'
    | 'ui.select'
    | 'ui.focus'
    | 'ui.scroll'
    | 'ui.tip'
    | 'ui.offer'
    | 'ui.message'
    | 'ui.fault'
    | 'classic.Stop'
    | 'classic.SubagentStop'
    | 'classic.Notification'
    | 'classic.StopFailure'
    | 'classic.PostCompact';
type MatcherOf<N extends NonStreamingEvent> = Matcher<Args<N>>;
type Proceed<N extends NonStreamingEvent> = ((input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, HarnessError>) & Pick<Next<N>, Meta>;
type HookHandler<N extends NonStreamingEvent, R> = (e: Frozen<Args<N>>, next: Proceed<N>) => Effect.Effect<EventResult<N>, Failure, R>;
type HookSpec<N extends NonStreamingEvent, R> = {
    readonly match?: MatcherOf<N>;
    readonly onError?: 'open' | ((e: Frozen<Args<N>>, error: HarnessError) => EventResult<N>);
    readonly run: HookHandler<N, R>;
};
type HookEntry<N extends NonStreamingEvent, R> = HookHandler<N, R> | HookSpec<N, R>;
type Hooks<R, E extends NonStreamingEvent = HookEventName> = { readonly [N in E]?: HookEntry<N, R> | undefined };
type TurnStepNext = ((input: Frozen<Args<'turn.step'>>) => Channel.Channel<Chunk<'turn.step'>, Cause.UnknownError, EventResult<'turn.step'>>) & Pick<StreamNext<'turn.step'>, Meta> & { readonly reply: (result: Pick<TurnStepResult, 'answer' | 'toolUses'>) => Channel.Channel<Chunk<'turn.step'>, never, TurnStepResult> };
type ToolsFor<A> = Record.ReadonlyRecord<string, Schema.Decoder<unknown, NoInfer<A> | Provided>>;
interface Mod<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>> {
    readonly options?: PluginOptions | undefined;
    readonly layer?: Layer.Layer<A, Failure, Provided>;
    readonly hooks?: Hooks<NoInfer<A> | Provided> & {
        readonly 'turn.step'?: ((e: Frozen<Args<'turn.step'>>, next: TurnStepNext) => Channel.Channel<Chunk<'turn.step'>, Failure, EventResult<'turn.step'>, unknown, unknown, unknown, NoInfer<A> | Provided>) | undefined;
    };
    readonly tools?: {
        readonly [K in keyof T]: Omit<ToolSpec, 'name' | 'inputSchema'> & {
            readonly input: T[K];
            readonly run: (input: NoInfer<T[K]>['Type'], e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<ToolCallResult, Failure, NoInfer<A> | Provided>;
        };
    };
    readonly agents?: Record.ReadonlyRecord<string, Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> & { readonly isOffered: boolean }>;
    readonly commands?: Record.ReadonlyRecord<
        string,
        Omit<CommandSpec, 'name'> & {
            readonly run: (e: Frozen<Args<'command.run'>>, next: Proceed<'command.run'>) => Effect.Effect<EventResult<'command.run'>, Failure, NoInfer<A> | Provided>;
        }
    >;
    readonly band?: makeUi<never, NoInfer<A> | Provided>['Band'];
    readonly render?: makeUi<S, NoInfer<A> | Provided>['Render'];
}
type LayerInput = Layer.Layer<never, Failure, Provided>;
type CompiledTool<R> = { readonly spec: Omit<ToolSpec, 'name'>; readonly run: (e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<EventResult<'tool.run'>, Failure, R> };
type CompiledCommand<R> = { readonly spec: Omit<CommandSpec, 'name'>; readonly run: (e: Frozen<Args<'command.run'>>, next: Proceed<'command.run'>) => Effect.Effect<EventResult<'command.run'>, Failure, R> };
type ThemeObservation = makeUi['ThemeObservation'];
type AgentOutcome = { readonly answer: string; readonly reason: TurnCompleteReason };
type Host<R, S> = {
    readonly ui: makeUi<S, R | Provided>['Instance'];
    readonly turns: SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>>;
    readonly blocked: Ref.Ref<HashSet.HashSet<readonly [string | undefined, string]>>;
    readonly completeAgent: (agentId: string, outcome: AgentOutcome) => Effect.Effect<void>;
};
type Live<R, S> = { readonly runtime: ManagedRuntime.ManagedRuntime<R | Provided, Failure>; readonly host: Promise<Host<R, S>> };
type MountState<R, S> = Pick<Mod<R, S>, 'band' | 'render'> & {
    readonly options: PluginOptions | undefined;
    readonly layer: Layer.Layer<R, Failure, Provided>;
    readonly tools: Record.ReadonlyRecord<string, CompiledTool<R | Provided>>;
    readonly agents: NonNullable<Mod['agents']>;
    readonly commands: Record.ReadonlyRecord<string, CompiledCommand<R | Provided>>;
    readonly live: MutableRef.MutableRef<Option.Option<Live<R, S>>>;
    readonly observedTheme: MutableRef.MutableRef<ThemeObservation>;
};

// --- [MODELS] --------------------------------------------------------------------------

const encodeJson = Schema.encodeUnknownOption(Schema.fromJsonString(Schema.Json));

// --- [OPERATIONS] ----------------------------------------------------------------------

const runHook = <A, E, R, X>(runtime: ManagedRuntime.ManagedRuntime<R, X>, effect: Effect.Effect<A, E, R>, signal: AbortSignal): Promise<A> =>
    runtime.runPromise(effect, { signal }).catch((error: unknown) => {
        signal.throwIfAborted();
        throw error;
    });
const attachNextMeta = <F extends object>(fn: F, next: Pick<Next<never>, Meta>) => Object.defineProperty(Object.assign(fn, { budget: next.budget, signal: next.signal, origin: next.origin }), 'budget', { get: () => next.budget });
const dedupeStopBlock =
    <E extends { readonly stop_hook_active: boolean; readonly agent_id?: string }, A extends { readonly block?: string }, P extends (input: E) => Effect.Effect<A, HarnessError>, R>(hook: (e: E, next: P) => Effect.Effect<A, Failure, R>, getHost: () => Option.Option<Promise<Pick<Host<never, never>, 'blocked'>>>) =>
    (e: E, next: P): Effect.Effect<A, Failure, R> =>
        e.stop_hook_active
            ? next(e)
            : Effect.gen(function* () {
                  const result = yield* hook(e, next);
                  const { block } = result;
                  const fresh =
                      block === undefined ||
                      (yield* getHost().pipe(
                          Option.match({
                              onNone: () => Effect.succeed(true),
                              onSome: (host) =>
                                  Effect.flatMap(
                                      Effect.promise(() => host),
                                      ({ blocked }) => Ref.modify(blocked, (held) => [!HashSet.has(held, [e.agent_id, block]), HashSet.add(held, [e.agent_id, block])] as const),
                                  ),
                          }),
                      ));
                  return fresh ? result : yield* next(e);
              });
const findDeclared = <A>(named: Record.ReadonlyRecord<string, string>, declarations: Record.ReadonlyRecord<string, A>, full: string) =>
    Option.flatMap(
        Record.findFirst(named, (name) => name === full),
        ([key]) => Option.map(Record.get(declarations, key), (declaration) => [key, declaration] as const),
    );
const findDeclaredCommand = <R>(named: Record.ReadonlyRecord<string, string>, commands: Record.ReadonlyRecord<string, CompiledCommand<R>>, input: string) => Option.orElse(findDeclared(named, commands, input), () => Record.findFirst(commands, ({ spec }) => spec.aliases?.includes(input) === true));

// --- [COMPOSITION] ---------------------------------------------------------------------

function startRuntime<R, S>($: EngineInterface, state: MountState<R, S>): Live<R, S> {
    return Option.getOrElse(state.live.current, () => {
        const ready = Promise.withResolvers<Host<R, S>>();
        const toolSpecs = Record.map(state.tools, Struct.get('spec'));
        const commandSpecs = Record.map(state.commands, Struct.get('spec'));
        const made = Layer.unwrap(
            Effect.gen(function* () {
                const turns = yield* SubscriptionRef.make(HashSet.empty<Option.Option<string>>());
                const bandRows = yield* Option.map(Option.fromUndefinedOr(state.band), () => Ref.make<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>({})).pipe(Effect.transposeOption);
                const blocked = yield* Ref.make(HashSet.empty<readonly [string | undefined, string]>());
                const background = yield* FiberSet.make<unknown, never>();
                const waiters = new Map<string, Deferred.Deferred<AgentOutcome>>();
                const early = new Map<string, AgentOutcome>();
                const inFlightSpawns = MutableRef.make(0);
                const ui = yield* makeUi($, {
                    ...(state.render === undefined ? {} : { render: state.render }),
                    ...Option.match(Option.all([Option.fromUndefinedOr(state.band), bandRows]), { onNone: () => ({}), onSome: ([band, rows]) => ({ band: { ...band, rows } }) }),
                    observedTheme: state.observedTheme,
                    run: (effect) => startRuntime($, state).runtime.runPromise(effect),
                });
                ready.resolve({
                    ui,
                    turns,
                    blocked,
                    completeAgent: (agentId, outcome) =>
                        UndefinedOr.match(waiters.get(agentId), {
                            onDefined: (deferred) =>
                                Effect.sync(() => {
                                    waiters.delete(agentId);
                                }).pipe(Effect.andThen(Deferred.succeed(deferred, outcome)), Effect.asVoid),
                            onUndefined: () =>
                                Effect.sync(() => {
                                    early.set(agentId, outcome);
                                }).pipe(Effect.when(Effect.sync(() => MutableRef.get(inFlightSpawns) > 0)), Effect.asVoid),
                        }),
                });
                return ui.follow.pipe(
                    Layer.provideMerge(state.layer),
                    Layer.provideMerge(
                        Layer.mergeAll(
                            Layer.effect(Engine, makeEngine($, { turns, band: bandRows, tools: toolSpecs, agents: state.agents, commands: commandSpecs, background, agentCompletions: { waiters, early, inFlightSpawns } })),
                            Layer.succeed(Model)(makeModel($)),
                            Layer.succeed(Store)(makeStore($)),
                            Ledger.layer,
                            Layer.succeed(Ui)(ui.service),
                        ),
                    ),
                    Layer.provideMerge(makePlatform($, state.options)),
                );
            }),
        ).pipe(ManagedRuntime.make);
        const entry: Live<R, S> = { runtime: made, host: ready.promise };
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

function serveEntry<R, S, N extends NonStreamingEvent>(
    $: EngineInterface,
    {
        state,
        e,
        next,
        entry,
    }: {
        readonly state: MountState<R, S>;
        readonly e: Frozen<Args<N>>;
        readonly next: ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, Meta | 'event'>;
        readonly entry: HookSpec<N, R | Provided>;
    },
) {
    const called = MutableRef.make(false);
    const initial: Proceed<N> = attachNextMeta(
        (input: Frozen<Args<N>>) =>
            HostCall.engine(next.event, 'next', () => {
                MutableRef.set(called, true);
                return next(input);
            }),
        next,
    );
    const { onError } = entry;
    return runHook(
        startRuntime($, state).runtime,
        entry.run(e, initial).pipe(
            Effect.mapError((failure) => (Schema.is(HarnessError)(failure) ? failure : HarnessError.of({ _tag: 'Failed', event: next.event }, next.event, failure))),
            Predicate.isFunction(onError) ? Effect.catch((error) => (MutableRef.get(called) ? Effect.fail(error) : Effect.logWarning(`${next.event} hook failed`, error).pipe(Effect.as(onError(e, error))))) : Function.identity,
        ),
        next.signal,
    );
}

function logHookFailure<E>($: EngineInterface, e: E, next: Caught & Pick<Next, 'event' | 'signal'>): void {
    const subject = Predicate.hasProperty(e, 'tool') && Predicate.isString(e.tool) ? `${next.event}:${e.tool}` : next.event;
    (next.signal.aborted ? Function.constVoid : () => $.ui.log([`${subject} hook failed`, next.error.kind, next.error.message].filter(Predicate.isString).join(': '), { to: 'debug' }))();
}

function recoverHook<E, R>($: EngineInterface, e: E, next: ((e: E) => R) & Caught & Pick<Next, 'event' | 'signal'>) {
    logHookFailure($, e, next);
    return next(e);
}

function failHook<E, R>($: EngineInterface, { e, next, fallback }: { readonly e: E; readonly next: ((e: E) => Promise<R>) & Caught & Pick<Next, 'event' | 'signal'>; readonly fallback: R }): Promise<R> {
    logHookFailure($, e, next);
    return next.called ? next(e) : Promise.resolve(fallback);
}

function invokeEntry<R, S, N extends NonStreamingEvent>(
    $: EngineInterface,
    {
        state,
        e,
        next,
        entry,
        skipOwn,
    }: {
        readonly state: MountState<R, S>;
        readonly e: Frozen<Args<N>>;
        readonly next: ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, Meta | 'event'>;
        readonly entry: HookSpec<N, R | Provided>;
        readonly skipOwn?: boolean;
    },
) {
    return skipOwn === true && next.origin.plugin === $.plugin.name ? next(e) : serveEntry($, { state, e, next, entry });
}

function catchEntry<E, R>(
    $: EngineInterface,
    {
        e,
        next,
        onError,
    }: {
        readonly e: E;
        readonly next: ((input: E) => Promise<R>) & Caught & Pick<Next, 'event' | 'signal'>;
        readonly onError: 'open' | ((e: E, error: HarnessError) => R) | undefined;
    },
): Promise<R> {
    return Predicate.isFunction(onError) ? failHook($, { e, next, fallback: onError(e, HarnessError.of({ _tag: 'Failed', event: next.event }, next.error.message ?? next.error.kind, next.error)) }) : recoverHook($, e, next);
}

function mountWith<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    on: On,
    {
        options,
        mod,
        mods,
    }: {
        readonly options: PluginOptions | undefined;
        readonly mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L };
        readonly mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[];
    },
): void {
    type Env = Layer.Success<L | L2> | Provided;
    const all = Array.prepend(mods, mod);
    const live = MutableRef.make<Option.Option<Live<Layer.Success<L | L2>, S>>>(Option.none());
    const disposeLive = Effect.suspend(() =>
        live.pipe(
            MutableRef.getAndSet(Option.none()),
            Option.map(({ runtime }) => runtime.disposeEffect),
            Effect.transposeOption,
            Effect.asVoid,
        ),
    );
    const withHost = (action: (host: Host<Layer.Success<L | L2>, S>) => Effect.Effect<void>) =>
        live.pipe(
            MutableRef.get,
            Option.map(({ host }) =>
                Effect.flatMap(
                    Effect.promise(() => host),
                    action,
                ),
            ),
            Effect.transposeOption,
            Effect.asVoid,
        );
    const updateTurns = (change: (agent: Option.Option<string>) => (held: HashSet.HashSet<Option.Option<string>>) => HashSet.HashSet<Option.Option<string>>, agentId: string | undefined) => withHost(({ turns }) => SubscriptionRef.update(turns, change(Option.fromUndefinedOr(agentId))));
    const state: MountState<Layer.Success<L | L2>, S> = {
        options,
        layer: Layer.mergeAll(...Array.map(all, (item): L | L2 | Layer.Layer<never> => item.layer ?? Layer.empty)),
        tools: Record.map(Record.fromEntries(all.flatMap((item) => Record.toEntries(item.tools ?? {}))), ({ input, run, ...spec }): CompiledTool<Env> => {
            const decode = Schema.decodeUnknownEffect(input);
            return {
                spec: { ...spec, inputSchema: Tool.getJsonSchemaFromSchema(input) },
                run: (e, next) => Effect.flatMap(decode(Struct.omit(e, ['tool', 'tool_use_id', 'agentId', 'requestMeta'])), (decoded) => run(decoded, e, next)),
            };
        }),
        agents: Record.fromEntries(all.flatMap((item) => Record.toEntries(item.agents ?? {}))),
        commands: Record.map(Record.fromEntries(all.flatMap((item) => Record.toEntries(item.commands ?? {}))), ({ run, ...spec }): CompiledCommand<Env> => ({ spec, run })),
        live,
        observedTheme: MutableRef.make<ThemeObservation>([0, Option.none()]),
        ...Struct.pick(mod, ['band', 'render']),
    };
    const turnSteps = all.flatMap(({ hooks }) => Array.fromNullishOr(hooks?.['turn.step']));
    const onceBlocked = <N extends 'classic.Stop' | 'classic.SubagentStop'>(entry: HookSpec<N, Env>): HookSpec<N, Env> => ({ ...entry, run: dedupeStopBlock(entry.run, () => live.pipe(MutableRef.get, Option.map(Struct.get('host')))) });
    const registrations: { readonly [N in HookEventName]: (entry: HookSpec<N, Env>) => void } = {
        'session.start': (entry) => {
            on('session.start', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.end': (entry) => {
            on('session.end', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.compact': (entry) => {
            on('session.compact', entry.match ?? { messages: {} }, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.load': (entry) => {
            on('session.load', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.append': (entry) => {
            on('session.append', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.send': (entry) => {
            on('session.send', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.receive': (entry) => {
            on('session.receive', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.stop': (entry) => {
            on('session.stop', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.attach': (entry) => {
            on('session.attach', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.detach': (entry) => {
            on('session.detach', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.state': (entry) => {
            on('session.state', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'session.measure': (entry) => {
            on('session.measure', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'plugin.register': (entry) => {
            on('plugin.register', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'command.run': (entry) => {
            on('command.run', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'command.describe': (entry) => {
            on('command.describe', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'config.describe': (entry) => {
            on('config.describe', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'config.set': (entry) => {
            on('config.set', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'turn.start': (entry) => {
            on('turn.start', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'turn.complete': (entry) => {
            on('turn.complete', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'model.complete': (entry) => {
            on('model.complete', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'model.fork': (entry) => {
            on('model.fork', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'agent.register': (entry) => {
            on('agent.register', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'agent.offer': (entry) => {
            on('agent.offer', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'agent.spawn': (entry) => {
            on('agent.spawn', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'agent.report': (entry) => {
            on('agent.report', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'tool.describe': (entry) => {
            on('tool.describe', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'tool.offer': (entry) => {
            on('tool.offer', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'tool.check': (entry) => {
            on('tool.check', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'tool.judge': (entry) => {
            on('tool.judge', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'tool.call': (entry) => {
            on('tool.call', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'skill.prompt': (entry) => {
            on<'skill.prompt', Record.ReadonlyRecord<never, never>>('skill.prompt', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.autocomplete': (entry) => {
            on('prompt.autocomplete', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.submit': (entry) => {
            on('prompt.submit', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.mention': (entry) => {
            on('prompt.mention', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.section': (entry) => {
            on('prompt.section', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.context': (entry) => {
            on('prompt.context', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.attachment': (entry) => {
            on<'prompt.attachment', Record.ReadonlyRecord<never, never>>('prompt.attachment', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.edit': (entry) => {
            on('prompt.edit', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.change': (entry) => {
            on('prompt.change', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.compose': (entry) => {
            on('prompt.compose', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.fill': (entry) => {
            on('prompt.fill', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.paint': (entry) => {
            on('prompt.paint', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'prompt.suggest': (entry) => {
            on('prompt.suggest', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.press': (entry) => {
            on('ui.press', entry.match ?? { plugin: '*' }, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.input': (entry) => {
            on('ui.input', entry.match ?? { plugin: '*' }, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.select': (entry) => {
            on('ui.select', entry.match ?? { plugin: '*' }, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.focus': (entry) => {
            on('ui.focus', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.scroll': (entry) => {
            on('ui.scroll', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.tip': (entry) => {
            on('ui.tip', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.offer': (entry) => {
            on('ui.offer', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.message': (entry) => {
            on('ui.message', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'ui.fault': (entry) => {
            on('ui.fault', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'classic.Stop': (entry) => {
            on('classic.Stop', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry: onceBlocked(entry) })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'classic.SubagentStop': (entry) => {
            on('classic.SubagentStop', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry: onceBlocked(entry) })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'classic.Notification': (entry) => {
            on('classic.Notification', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'classic.StopFailure': (entry) => {
            on('classic.StopFailure', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
        'classic.PostCompact': (entry) => {
            on('classic.PostCompact', entry.match ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
        },
    };
    const register = <N extends HookEventName>(event: N, { [event]: entry }: Hooks<Env>) => {
        if (entry !== undefined) {
            registrations[event](Predicate.isFunction(entry) ? { run: entry } : entry);
        }
    };
    const lifecycle: Hooks<Env> = {
        'session.start': (e, next) => next(e),
        'session.end': (e, next) => Effect.ensuring(next(e), e.reason === 'clear' || e.reason === 'resume' ? withHost(({ turns, blocked }) => Effect.all([SubscriptionRef.set(turns, HashSet.empty()), Ref.set(blocked, HashSet.empty())], { discard: true })) : disposeLive),
        'session.compact': (e, next) => Effect.tap(next(e), (result) => (e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined ? withHost(({ ui }) => ui.compact) : Effect.void).pipe(Effect.asVoid)),
        'turn.start': (e, next) => Effect.andThen(updateTurns(HashSet.add, e.agentId), next(e)),
        'turn.complete': (e, next) =>
            Effect.all(
                [
                    updateTurns(HashSet.remove, e.agentId),
                    Option.fromUndefinedOr(e.agentId).pipe(
                        Option.map((agentId) => withHost(({ completeAgent }) => completeAgent(agentId, { answer: e.answer, reason: e.reason }))),
                        Effect.transposeOption,
                        Effect.asVoid,
                    ),
                ],
                { discard: true },
            ).pipe(Effect.andThen(next(e))),
    };
    const tables: readonly Hooks<Env>[] = [lifecycle, ...all.flatMap(({ hooks }) => Array.fromNullishOr(hooks).map((table) => Struct.omit(table, ['turn.step'])))];
    tables.forEach((table) => {
        Struct.keys(registrations).forEach((event) => {
            register(event, table);
        });
    });
    on('theme.*', ($, e, next) => {
        const { plugin } = next.origin;
        const observed = next.is('theme.set', e) ? Option.some({ plugin, attributes: e }) : Option.none();
        return plugin === $.plugin.name
            ? next(e)
            : next(e).then((answer) => {
                  MutableRef.update(state.observedTheme, (held): ThemeObservation => (answer.deny === undefined ? [held[0] + 1, observed] : held));
                  return answer;
              });
    }).catch(recoverHook);
    const renderComponents = state.render === undefined ? [] : Struct.keys(Struct.omit(state.render, ['state'])).filter((component) => state.render?.[component] !== undefined);
    const panes = state.render?.Pane;
    const commandNames = Array.dedupe(Record.toEntries(state.commands).flatMap(([key, { spec }]) => [key, ...(spec.aliases ?? [])]));
    if (Array.isReadonlyArrayNonEmpty(turnSteps)) {
        // @effect-diagnostics-next-line asyncFunction:off
        on('turn.step', async function* ($, e, next) {
            const failed = (stage: string) => (cause: unknown) => (Cause.isUnknownError(cause) ? cause : new Cause.UnknownError(cause, `${next.event} ${stage} failed`));
            const reply = ({ answer, toolUses }: Pick<TurnStepResult, 'answer' | 'toolUses'>) =>
                Channel.unwrap(
                    Effect.gen(function* () {
                        const random = yield* SecureRandom.SecureRandom;
                        const prepared = yield* Effect.forEach(toolUses, ({ name, input }) => Effect.map(random.uuidV7(), (id) => ({ id: `toolu_${id.replaceAll('-', '')}`, name, json: Option.getOrElse(encodeJson(input ?? {}), () => '{}') })));
                        const text = answer === '' ? [] : [{ kind: 'text', index: 0, text: answer } as const];
                        const stopReason = Array.isReadonlyArrayNonEmpty(toolUses) ? 'tool_use' : 'end_turn';
                        return Channel.fromIterable<Chunk<'turn.step'>, TurnStepResult>({
                            *[Symbol.iterator]() {
                                yield* text;
                                yield* prepared.flatMap(
                                    ({ id, name, json }, at) =>
                                        [
                                            { kind: 'tool', index: text.length + at, id, name },
                                            { kind: 'input', index: text.length + at, json },
                                        ] as const,
                                );
                                yield { kind: 'stop', stopReason, usage: null } as const;
                                return { turnId: e.turnId, index: e.index, answer, toolUses, stopReason, usage: null };
                            },
                        });
                    }),
                ).pipe(Channel.provide(SecureRandom.layerWebCrypto));
            const { runtime } = startRuntime($, state);
            const pulled = Channel.contextWith((context: Context.Context<Env>) =>
                turnSteps.reduceRight<TurnStepNext>(
                    (onward, hook) =>
                        Object.assign(
                            attachNextMeta((input: Frozen<Args<'turn.step'>>) => hook(input, onward).pipe(Channel.provideContext(context), Channel.mapError(failed('hook'))), next),
                            { reply },
                        ),
                    Object.assign(
                        attachNextMeta((input: Frozen<Args<'turn.step'>>) => Channel.fromAsyncIterable(next(input), failed('next')), next),
                        { reply },
                    ),
                )(e),
            );
            const opened = runtime.runPromise(
                Effect.gen(function* () {
                    const scope = yield* Scope.make();
                    const pull = yield* Channel.toPullScoped(pulled, scope);
                    const close = Scope.close(scope, Exit.void);
                    const read = pull.pipe(
                        Effect.map((value): IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>> => ({ done: false, value })),
                        Pull.catchDone((value) => Effect.succeed<IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>>>({ done: true, value })),
                        Effect.onExit((exit) => (Exit.isFailure(exit) || exit.value.done === true ? close : Effect.void)),
                    );
                    return { read, close };
                }),
            );
            const closeOpened = () => opened.then(({ close }) => runtime.runPromise(close));
            const generator: AsyncGenerator<Chunk<'turn.step'>, EventResult<'turn.step'>> = {
                next: () => opened.then(({ read }) => runHook(runtime, read, next.signal)),
                return: (value): Promise<IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>>> => Promise.all([closeOpened(), value]).then(([, held]) => ({ done: true, value: held })),
                throw: (cause: unknown) => opened.then(({ close }) => runtime.runPromise(Effect.andThen(close, Effect.die(cause)))),
                [Symbol.asyncIterator]: () => generator,
                [Symbol.asyncDispose]: closeOpened,
            };
            return yield* generator;
        });
    }
    if (!Record.isEmptyReadonlyRecord(state.tools)) {
        on('tool.run', { tool: new RegExp(`^(?:mcp__(?:[A-Za-z0-9-]|_(?!_))+__)?(?:${Record.keys(state.tools).map(RegExp.escape).join('|')})$`, 'u') }, ($, e, next) =>
            serveEntry($, {
                state,
                e,
                next,
                entry: {
                    run: Effect.fnUntraced(function* (input, onward) {
                        const { plugin } = yield* Engine;
                        return yield* Option.match(findDeclared(plugin.tools, state.tools, input.tool), {
                            onNone: () => onward(input),
                            onSome: ([key, tool]) =>
                                Effect.catchCause(tool.run(input, onward), (cause) => {
                                    const squashed = Cause.squash(cause);
                                    return Effect.as(Effect.logWarning('tool failed', cause).pipe(Effect.annotateLogs({ tool: key })), { deny: `${key}: ${Error.isError(squashed) ? squashed.message : Formatter.format(squashed)}` });
                                }),
                        });
                    }),
                },
            }),
        ).catch(($, e, next) => failHook($, { e, next, fallback: { deny: `${e.tool} hook failed: ${next.error.kind}` } }));
    }
    if (!Record.isEmptyReadonlyRecord(state.agents)) {
        on('agent.offer', { agent: new RegExp(`^(?:[A-Za-z0-9_-]+:)?(?:${Record.keys(state.agents).map(RegExp.escape).join('|')})$`, 'u') }, ($, e, next) =>
            serveEntry($, {
                state,
                e,
                next,
                entry: {
                    run: Effect.fnUntraced(function* (input, onward) {
                        const { plugin } = yield* Engine;
                        return yield* Option.match(findDeclared(plugin.agents, state.agents, input.agent), {
                            onNone: () => onward(input),
                            onSome: ([, { isOffered }]) => (isOffered || onward.origin.plugin === plugin.name ? onward(input) : Effect.succeed({ isOffered: false })),
                        });
                    }),
                },
            }),
        ).catch(($, e, next) => failHook($, { e, next, fallback: { isOffered: false } }));
    }
    if (!Record.isEmptyReadonlyRecord(state.commands)) {
        on('command.run', { command: new RegExp(`^(?:${commandNames.map(RegExp.escape).join('|')})$`, 'u') }, ($, e, next) =>
            serveEntry($, {
                state,
                e,
                next,
                entry: {
                    run: Effect.fnUntraced(function* (input, onward) {
                        const { plugin } = yield* Engine;
                        return yield* Option.match(findDeclaredCommand(plugin.commands, state.commands, input.command), {
                            onNone: () => onward(input),
                            onSome: ([key, command]) =>
                                Effect.catchCause(command.run(input, onward), (cause) => {
                                    const squashed = Cause.squash(cause);
                                    return Effect.as(Effect.logWarning('command failed', cause).pipe(Effect.annotateLogs({ command: key })), {
                                        text: `/${input.command} failed: ${Error.isError(squashed) ? squashed.message : Formatter.format(squashed)}`,
                                        isTextDisplayOnly: true as const,
                                    });
                                }),
                        });
                    }),
                },
            }),
        ).catch(($, e, next) => failHook($, { e, next, fallback: { text: `/${e.command} hook failed: ${next.error.kind}`, isTextDisplayOnly: true } }));
    }
    if (Array.isReadonlyArrayNonEmpty(renderComponents)) {
        on('ui.render', { component: renderComponents }, ($, e, next) => {
            const active = startRuntime($, state);
            return runHook(
                active.runtime,
                Effect.flatMap(
                    Effect.promise(() => active.host),
                    ({ ui }) => ui.draw(e, next),
                ),
                next.signal,
            );
        }).catch(recoverHook);
    }
    if (state.render?.Backdrop !== undefined && Record.values(state.render.Backdrop).some((scene) => scene.pointer !== undefined)) {
        on('ui.pointer', (_, e, next) =>
            state.live.pipe(
                MutableRef.get,
                Option.match({
                    onNone: () => next(e),
                    onSome: ({ runtime, host }) =>
                        runHook(
                            runtime,
                            Effect.flatMap(
                                Effect.promise(() => host),
                                ({ ui }) => ui.pointer(e, next),
                            ),
                            next.signal,
                        ),
                }),
            ),
        ).catch(recoverHook);
    }
    if (panes !== undefined && Record.values(panes).some((pane) => pane.closes !== undefined)) {
        on('ui.close', ($, e, next) => {
            const active = panes[e.id]?.closes === undefined ? undefined : startRuntime($, state);
            return active === undefined
                ? next(e)
                : runHook(
                      active.runtime,
                      Effect.flatMap(
                          Effect.promise(() => active.host),
                          ({ ui }) => ui.closePane(e, next),
                      ),
                      next.signal,
                  );
        }).catch(recoverHook);
    }
    if (state.band !== undefined) {
        on('ui.render', { component: 'AbovePrompt' }, (_, e, next) =>
            state.live.pipe(
                MutableRef.get,
                Option.match({
                    onNone: () => next(e),
                    onSome: ({ runtime, host }) =>
                        runHook(
                            runtime,
                            Effect.flatMap(
                                Effect.promise(() => host),
                                ({ ui }) => ui.drawBand(e, next),
                            ),
                            next.signal,
                        ),
                }),
            ),
        ).catch(recoverHook);
    }
}

function mount<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>>(on: On, mod: Mod<A, S, T>): void;
function mount<A = never, B = never, S = never, T extends ToolsFor<A | B> = ToolsFor<A | B>, T2 extends ToolsFor<A | B> = ToolsFor<A | B>>(
    on: On,
    mod: Omit<Mod<NoInfer<A> | NoInfer<B>, S, T>, 'layer'> & { readonly layer?: Layer.Layer<A, Failure, Provided> },
    second: Omit<Mod<NoInfer<A> | NoInfer<B>, never, T2>, 'options' | 'band' | 'render' | 'layer'> & { readonly layer?: Layer.Layer<B, Failure, Provided> },
): void;
function mount<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'options' | 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): void;
function mount<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'options' | 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): void {
    mountWith(on, { options: mod.options, mod, mods });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
