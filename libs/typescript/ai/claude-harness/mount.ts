import type { Args, Caught, Chunk, CommandSpec, EngineInterface, EventName, EventResult, Frozen, Matcher, Next, On, PluginOptions, StreamingEventName, StreamNext, ToolCallResult, ToolSpec, TurnCompleteReason, TurnStepResult } from 'claude-code';
import { Array, Cause, Channel, type Context, Deferred, Effect, Exit, FiberSet, Formatter, Function, HashSet, Layer, ManagedRuntime, MutableRef, Option, Predicate, Pull, Record, Ref, Schema, Scope, Struct, SubscriptionRef } from 'effect';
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
const normalizeHook = <N extends NonStreamingEvent, R>(entry: HookEntry<N, R>): HookSpec<N, R> => (Predicate.isFunction(entry) ? { run: entry } : entry);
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
                        Option.match(Option.fromUndefinedOr(waiters.get(agentId)), {
                            onSome: (deferred) =>
                                Effect.sync(() => {
                                    waiters.delete(agentId);
                                }).pipe(Effect.andThen(Deferred.succeed(deferred, outcome)), Effect.asVoid),
                            onNone: () =>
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
    const wrapStop = <N extends 'classic.Stop' | 'classic.SubagentStop'>(entry: HookEntry<N, Env> | undefined): HookEntry<N, Env> | undefined =>
        Option.fromUndefinedOr(entry).pipe(
            Option.map((raw) => {
                const normalized = normalizeHook(raw);
                return { ...normalized, run: dedupeStopBlock(normalized.run, () => live.pipe(MutableRef.get, Option.map(Struct.get('host')))) };
            }),
            Option.getOrUndefined,
        );
    const wire = <N extends HookEventName>(entry: HookEntry<N, Env> | undefined, register: (entry: HookSpec<N, Env>, match: MatcherOf<N> | undefined) => void, defaultMatch?: MatcherOf<N>): void =>
        Option.match(Option.fromUndefinedOr(entry), {
            onNone: Function.constVoid,
            onSome: (raw) => {
                const normalized = normalizeHook(raw);
                register(normalized, normalized.match ?? defaultMatch);
            },
        });
    const registrations = {
        'session.start': (table: Hooks<Env>) =>
            wire(table['session.start'], (entry, m) => {
                on('session.start', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.end': (table: Hooks<Env>) =>
            wire(table['session.end'], (entry, m) => {
                on('session.end', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.compact': (table: Hooks<Env>) =>
            wire(
                table['session.compact'],
                (entry, m) => {
                    on('session.compact', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
                },
                { messages: {} },
            ),
        'session.load': (table: Hooks<Env>) =>
            wire(table['session.load'], (entry, m) => {
                on('session.load', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.append': (table: Hooks<Env>) =>
            wire(table['session.append'], (entry, m) => {
                on('session.append', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.send': (table: Hooks<Env>) =>
            wire(table['session.send'], (entry, m) => {
                on('session.send', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.receive': (table: Hooks<Env>) =>
            wire(table['session.receive'], (entry, m) => {
                on('session.receive', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.stop': (table: Hooks<Env>) =>
            wire(table['session.stop'], (entry, m) => {
                on('session.stop', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.attach': (table: Hooks<Env>) =>
            wire(table['session.attach'], (entry, m) => {
                on('session.attach', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.detach': (table: Hooks<Env>) =>
            wire(table['session.detach'], (entry, m) => {
                on('session.detach', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.state': (table: Hooks<Env>) =>
            wire(table['session.state'], (entry, m) => {
                on('session.state', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'session.measure': (table: Hooks<Env>) =>
            wire(table['session.measure'], (entry, m) => {
                on('session.measure', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'plugin.register': (table: Hooks<Env>) =>
            wire(table['plugin.register'], (entry, m) => {
                on('plugin.register', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'command.run': (table: Hooks<Env>) =>
            wire(table['command.run'], (entry, m) => {
                on('command.run', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'command.describe': (table: Hooks<Env>) =>
            wire(table['command.describe'], (entry, m) => {
                on('command.describe', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'config.describe': (table: Hooks<Env>) =>
            wire(table['config.describe'], (entry, m) => {
                on('config.describe', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'config.set': (table: Hooks<Env>) =>
            wire(table['config.set'], (entry, m) => {
                on('config.set', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'turn.start': (table: Hooks<Env>) =>
            wire(table['turn.start'], (entry, m) => {
                on('turn.start', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'turn.complete': (table: Hooks<Env>) =>
            wire(table['turn.complete'], (entry, m) => {
                on('turn.complete', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'model.complete': (table: Hooks<Env>) =>
            wire(table['model.complete'], (entry, m) => {
                on('model.complete', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'model.fork': (table: Hooks<Env>) =>
            wire(table['model.fork'], (entry, m) => {
                on('model.fork', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'agent.register': (table: Hooks<Env>) =>
            wire(table['agent.register'], (entry, m) => {
                on('agent.register', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'agent.offer': (table: Hooks<Env>) =>
            wire(table['agent.offer'], (entry, m) => {
                on('agent.offer', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'agent.spawn': (table: Hooks<Env>) =>
            wire(table['agent.spawn'], (entry, m) => {
                on('agent.spawn', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'agent.report': (table: Hooks<Env>) =>
            wire(table['agent.report'], (entry, m) => {
                on('agent.report', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'tool.describe': (table: Hooks<Env>) =>
            wire(table['tool.describe'], (entry, m) => {
                on('tool.describe', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'tool.offer': (table: Hooks<Env>) =>
            wire(table['tool.offer'], (entry, m) => {
                on('tool.offer', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'tool.check': (table: Hooks<Env>) =>
            wire(table['tool.check'], (entry, m) => {
                on('tool.check', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'tool.judge': (table: Hooks<Env>) =>
            wire(table['tool.judge'], (entry, m) => {
                on('tool.judge', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'tool.call': (table: Hooks<Env>) =>
            wire(table['tool.call'], (entry, m) => {
                on('tool.call', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry, skipOwn: true })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'skill.prompt': (table: Hooks<Env>) =>
            wire(table['skill.prompt'], (entry, m) => {
                on<'skill.prompt', Record.ReadonlyRecord<never, never>>('skill.prompt', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.autocomplete': (table: Hooks<Env>) =>
            wire(table['prompt.autocomplete'], (entry, m) => {
                on('prompt.autocomplete', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.submit': (table: Hooks<Env>) =>
            wire(table['prompt.submit'], (entry, m) => {
                on('prompt.submit', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.mention': (table: Hooks<Env>) =>
            wire(table['prompt.mention'], (entry, m) => {
                on('prompt.mention', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.section': (table: Hooks<Env>) =>
            wire(table['prompt.section'], (entry, m) => {
                on('prompt.section', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.context': (table: Hooks<Env>) =>
            wire(table['prompt.context'], (entry, m) => {
                on('prompt.context', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.attachment': (table: Hooks<Env>) =>
            wire(table['prompt.attachment'], (entry, m) => {
                on<'prompt.attachment', Record.ReadonlyRecord<never, never>>('prompt.attachment', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.edit': (table: Hooks<Env>) =>
            wire(table['prompt.edit'], (entry, m) => {
                on('prompt.edit', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.change': (table: Hooks<Env>) =>
            wire(table['prompt.change'], (entry, m) => {
                on('prompt.change', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.compose': (table: Hooks<Env>) =>
            wire(table['prompt.compose'], (entry, m) => {
                on('prompt.compose', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.fill': (table: Hooks<Env>) =>
            wire(table['prompt.fill'], (entry, m) => {
                on('prompt.fill', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.paint': (table: Hooks<Env>) =>
            wire(table['prompt.paint'], (entry, m) => {
                on('prompt.paint', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'prompt.suggest': (table: Hooks<Env>) =>
            wire(table['prompt.suggest'], (entry, m) => {
                on('prompt.suggest', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'ui.press': (table: Hooks<Env>) =>
            wire(
                table['ui.press'],
                (entry, m) => {
                    on('ui.press', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
                },
                { plugin: '*' },
            ),
        'ui.input': (table: Hooks<Env>) =>
            wire(
                table['ui.input'],
                (entry, m) => {
                    on('ui.input', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
                },
                { plugin: '*' },
            ),
        'ui.select': (table: Hooks<Env>) =>
            wire(
                table['ui.select'],
                (entry, m) => {
                    on('ui.select', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
                },
                { plugin: '*' },
            ),
        'ui.focus': (table: Hooks<Env>) =>
            wire(table['ui.focus'], (entry, m) => {
                on('ui.focus', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'ui.scroll': (table: Hooks<Env>) =>
            wire(table['ui.scroll'], (entry, m) => {
                on('ui.scroll', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'ui.tip': (table: Hooks<Env>) =>
            wire(table['ui.tip'], (entry, m) => {
                on('ui.tip', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'ui.offer': (table: Hooks<Env>) =>
            wire(table['ui.offer'], (entry, m) => {
                on('ui.offer', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'ui.message': (table: Hooks<Env>) =>
            wire(table['ui.message'], (entry, m) => {
                on('ui.message', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'ui.fault': (table: Hooks<Env>) =>
            wire(table['ui.fault'], (entry, m) => {
                on('ui.fault', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'classic.Stop': (table: Hooks<Env>) =>
            wire(wrapStop(table['classic.Stop']), (entry, m) => {
                on('classic.Stop', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'classic.SubagentStop': (table: Hooks<Env>) =>
            wire(wrapStop(table['classic.SubagentStop']), (entry, m) => {
                on('classic.SubagentStop', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'classic.Notification': (table: Hooks<Env>) =>
            wire(table['classic.Notification'], (entry, m) => {
                on('classic.Notification', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'classic.StopFailure': (table: Hooks<Env>) =>
            wire(table['classic.StopFailure'], (entry, m) => {
                on('classic.StopFailure', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
        'classic.PostCompact': (table: Hooks<Env>) =>
            wire(table['classic.PostCompact'], (entry, m) => {
                on('classic.PostCompact', m ?? {}, ($, e, next) => invokeEntry($, { state, e, next, entry })).catch(($, e, next) => catchEntry($, { e, next, onError: entry.onError }));
            }),
    } satisfies Record<HookEventName, (table: Hooks<Env>) => void>;
    const lifecycle: Hooks<Env> = {
        'session.start': (e, next) => next(e),
        'session.end': (e, next) => Effect.ensuring(next(e), e.reason === 'clear' || e.reason === 'resume' ? withHost(({ turns, blocked }) => Effect.all([SubscriptionRef.set(turns, HashSet.empty()), Ref.set(blocked, HashSet.empty())], { discard: true })) : disposeLive),
        'session.compact': (e, next) => Effect.tap(next(e), (result) => withHost(({ ui }) => ui.compact).pipe(Effect.when(Effect.succeed(e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined)), Effect.asVoid)),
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
        Record.values(registrations).forEach((registerEvent) => {
            registerEvent(table);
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
    [
        {
            enabled: Array.isReadonlyArrayNonEmpty(turnSteps),
            register: () => {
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
                                Effect.onExit((exit) => Effect.when(close, Effect.succeed(Exit.isFailure(exit) || exit.value.done === true))),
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
            },
        },
        {
            enabled: !Record.isEmptyReadonlyRecord(state.tools),
            register: () => {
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
            },
        },
        {
            enabled: !Record.isEmptyReadonlyRecord(state.agents),
            register: () => {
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
            },
        },
        {
            enabled: !Record.isEmptyReadonlyRecord(state.commands),
            register: () => {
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
            },
        },
        {
            enabled: Array.isReadonlyArrayNonEmpty(renderComponents),
            register: () => {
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
            },
        },
        {
            enabled: state.render?.Backdrop !== undefined && Record.values(state.render.Backdrop).some((scene) => scene.pointer !== undefined),
            register: () => {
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
            },
        },
        {
            enabled: panes !== undefined && Record.values(panes).some((pane) => pane.closes !== undefined),
            register: () => {
                on('ui.close', ($, e, next) => {
                    const active = panes?.[e.id]?.closes === undefined ? undefined : startRuntime($, state);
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
            },
        },
        {
            enabled: state.band !== undefined,
            register: () => {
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
            },
        },
    ]
        .filter(({ enabled }) => enabled)
        .forEach(({ register }) => {
            register();
        });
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
