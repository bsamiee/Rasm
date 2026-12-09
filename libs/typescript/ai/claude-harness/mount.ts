import type { Args, Caught, Chunk, EngineInterface, EventName, EventResult, Frozen, Next, On, StreamingEventName, StreamNext, ToolCallResult, ToolSpec, TurnStepResult } from 'claude-code';
import { Array, Cause, Channel, type Context, Effect, Exit, Formatter, Function, HashSet, Layer, ManagedRuntime, MutableRef, Option, Predicate, Pull, Record, Ref, Schema, Scope, Struct, SubscriptionRef } from 'effect';
import { Tool } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { HarnessError } from '#/errors';
import { HostCall } from '#/host/call';
import { makeEngine } from '#/host/engine';
import { makePlatform } from '#/host/platform';
import { makeUi } from '#/host/ui';
import { Engine } from '#/session/engine';
import { Ledger } from '#/session/ledger';
import { Ui } from '#/session/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Provided = Layer.Success<ReturnType<typeof makePlatform>> | Engine | Ui | Ledger;
type Failure = Error | { readonly _tag: string };
type Meta = 'budget' | 'signal' | 'origin';
type NonStreamingEvent = Exclude<EventName, StreamingEventName>;
type HookEventName =
    | 'session.start'
    | 'session.end'
    | 'session.compact'
    | 'session.receive'
    | 'session.stop'
    | 'session.attach'
    | 'session.detach'
    | 'session.state'
    | 'plugin.register'
    | 'turn.start'
    | 'turn.complete'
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
    | 'prompt.submit'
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
type Proceed<N extends NonStreamingEvent> = ((input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, HarnessError>) & Pick<Next<N>, Meta>;
type Hooks<R, E extends NonStreamingEvent = HookEventName> = { readonly [N in E]?: ((e: Frozen<Args<N>>, next: Proceed<N>) => Effect.Effect<EventResult<N>, Failure, R>) | undefined };
type TurnStepNext = ((input: Frozen<Args<'turn.step'>>) => Channel.Channel<Chunk<'turn.step'>, Cause.UnknownError, EventResult<'turn.step'>>) & Pick<StreamNext<'turn.step'>, Meta> & { readonly reply: (result: Pick<TurnStepResult, 'answer' | 'toolUses'>) => Channel.Channel<Chunk<'turn.step'>, never, TurnStepResult> };
type ToolsFor<A> = Record.ReadonlyRecord<string, Schema.Decoder<unknown, NoInfer<A> | Provided>>;
interface Mod<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>> {
    readonly layer?: Layer.Layer<A, Failure, Provided>;
    readonly hooks?: Hooks<NoInfer<A> | Provided> & { readonly 'turn.step'?: ((e: Frozen<Args<'turn.step'>>, next: TurnStepNext) => Channel.Channel<Chunk<'turn.step'>, Failure, EventResult<'turn.step'>, unknown, unknown, unknown, NoInfer<A> | Provided>) | undefined };
    readonly tools?: {
        readonly [K in keyof T]: Omit<ToolSpec, 'name' | 'inputSchema'> & {
            readonly input: T[K];
            readonly run: (input: NoInfer<T[K]>['Type'], e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<ToolCallResult, Failure, NoInfer<A> | Provided>;
        };
    };
    readonly agents?: Record.ReadonlyRecord<string, Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> & { readonly isOffered: boolean }>;
    readonly band?: makeUi<never, NoInfer<A> | Provided>['Band'];
    readonly render?: makeUi<S, NoInfer<A> | Provided>['Render'];
}
type LayerInput = Layer.Layer<never, Failure, Provided>;
type CompiledTool<R> = { readonly spec: Omit<ToolSpec, 'name'>; readonly run: (e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<EventResult<'tool.run'>, Failure, R> };
type ThemeObservation = makeUi['ThemeObservation'];
type Host<R, S> = {
    readonly ui: makeUi<S, R | Provided>['Instance'];
    readonly turns: SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>>;
    readonly blocked: Ref.Ref<HashSet.HashSet<readonly [string | undefined, string]>>;
};
type Live<R, S> = { readonly runtime: ManagedRuntime.ManagedRuntime<R | Provided, Failure>; readonly host: Promise<Host<R, S>> };
type MountState<R, S> = Pick<Mod<R, S>, 'band' | 'render'> & {
    readonly layer: Layer.Layer<R, Failure, Provided>;
    readonly tables: readonly Hooks<R | Provided, NonStreamingEvent>[];
    readonly tools: Record.ReadonlyRecord<string, CompiledTool<R | Provided>>;
    readonly agents: NonNullable<Mod['agents']>;
    readonly live: MutableRef.MutableRef<Option.Option<Live<R, S>>>;
    readonly observedTheme: MutableRef.MutableRef<ThemeObservation>;
};

// --- [MODELS] --------------------------------------------------------------------------

const encodeJson = Schema.encodeUnknownOption(Schema.fromJsonString(Schema.Unknown));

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

// --- [COMPOSITION] ---------------------------------------------------------------------

function startRuntime<R, S>($: EngineInterface, state: MountState<R, S>): Live<R, S> {
    return Option.getOrElse(state.live.current, () => {
        const ready = Promise.withResolvers<Host<R, S>>();
        const toolSpecs = Record.map(state.tools, Struct.get('spec'));
        const made = Layer.unwrap(
            Effect.gen(function* () {
                const turns = yield* SubscriptionRef.make(HashSet.empty<Option.Option<string>>());
                const bandRows = yield* Option.map(Option.fromUndefinedOr(state.band), () => Ref.make<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>({})).pipe(Effect.transposeOption);
                const blocked = yield* Ref.make(HashSet.empty<readonly [string | undefined, string]>());
                const ui = yield* makeUi($, {
                    ...(state.render === undefined ? {} : { render: state.render }),
                    ...Option.match(Option.all([Option.fromUndefinedOr(state.band), bandRows]), { onNone: () => ({}), onSome: ([band, rows]) => ({ band: { ...band, rows } }) }),
                    observedTheme: state.observedTheme,
                    run: (effect) => startRuntime($, state).runtime.runPromise(effect),
                });
                ready.resolve({ ui, turns, blocked });
                return ui.follow.pipe(Layer.provideMerge(state.layer), Layer.provideMerge(Layer.mergeAll(Layer.effect(Engine, makeEngine($, { turns, band: bandRows, tools: toolSpecs, agents: state.agents })), Ledger.layer, Layer.succeed(Ui)(ui.service))), Layer.provideMerge(makePlatform($)));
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

function serveHook<R, S, N extends NonStreamingEvent>(
    $: EngineInterface,
    { state, e, next, tables = state.tables }: { readonly state: MountState<R, S>; readonly e: Frozen<Args<N>>; readonly next: ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, Meta | 'event'>; readonly tables?: readonly Hooks<R | Provided, N>[] },
) {
    const initial: Proceed<N> = attachNextMeta((input: Frozen<Args<N>>) => HostCall.engine(next.event, 'next', () => next(input)), next);
    return runHook(
        startRuntime($, state).runtime,
        Effect.flatMap(Effect.context<R | Provided>(), (context) =>
            tables
                .flatMap((table) => Array.fromNullishOr(table[next.event]))
                .reduceRight<Proceed<N>>(
                    (onward, hook) =>
                        attachNextMeta(
                            Function.flow(
                                (input: Frozen<Args<N>>) => hook(input, onward),
                                Effect.provideContext(context),
                                Effect.mapError((failure) => (Schema.is(HarnessError)(failure) ? failure : HarnessError.of({ _tag: 'Failed', event: next.event }, next.event, failure))),
                            ),
                            next,
                        ),
                    initial,
                )(e),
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

function mount<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>>(on: On, mod: Mod<A, S, T>): void;
function mount<A = never, B = never, S = never, T extends ToolsFor<A | B> = ToolsFor<A | B>, T2 extends ToolsFor<A | B> = ToolsFor<A | B>>(
    on: On,
    mod: Omit<Mod<NoInfer<A> | NoInfer<B>, S, T>, 'layer'> & { readonly layer?: Layer.Layer<A, Failure, Provided> },
    second: Omit<Mod<NoInfer<A> | NoInfer<B>, never, T2>, 'band' | 'render' | 'layer'> & { readonly layer?: Layer.Layer<B, Failure, Provided> },
): void;
function mount<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): void;
function mount<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    on: On,
    mod: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...mods: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): void {
    const all = Array.prepend(mods, mod);
    const live = MutableRef.make<Option.Option<Live<Layer.Success<L | L2>, S>>>(Option.none());
    const disposeLive = Effect.suspend(() =>
        live.pipe(
            MutableRef.getAndSet(Option.none()),
            Option.map(({ runtime }) => runtime.disposeEffect),
            Effect.transposeOption,
        ),
    );
    const updateTurns = (change: (agent: Option.Option<string>) => (held: HashSet.HashSet<Option.Option<string>>) => HashSet.HashSet<Option.Option<string>>, agentId: string | undefined) =>
        live.pipe(
            MutableRef.get,
            Option.map(({ host }) =>
                Effect.flatMap(
                    Effect.promise(() => host),
                    ({ turns }) => SubscriptionRef.update(turns, change(Option.fromUndefinedOr(agentId))),
                ),
            ),
            Effect.transposeOption,
        );
    const state: MountState<Layer.Success<L | L2>, S> = {
        layer: Layer.mergeAll(...Array.map(all, (item): L | L2 | Layer.Layer<never> => item.layer ?? Layer.empty)),
        tables: [
            {
                'session.start': (e, next) => next(e),
                'session.end': (e, next) => Effect.ensuring(next(e), disposeLive),
                'session.compact': (e, next) =>
                    Effect.tap(next(e), (result) =>
                        live.pipe(
                            MutableRef.get,
                            Option.filter(() => e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined),
                            Option.map(({ host }) =>
                                Effect.flatMap(
                                    Effect.promise(() => host),
                                    ({ ui }) => ui.compact,
                                ),
                            ),
                            Effect.transposeOption,
                        ),
                    ),
                'turn.start': (e, next) => Effect.andThen(updateTurns(HashSet.add, e.agentId), next(e)),
                'turn.complete': (e, next) => Effect.andThen(updateTurns(HashSet.remove, e.agentId), next(e)),
            },
            ...all.flatMap(({ hooks }) =>
                Array.fromNullishOr(hooks).map((table) =>
                    Struct.evolve(Struct.omit(table, ['turn.step']), {
                        'classic.Stop': (hook) => (hook === undefined ? undefined : dedupeStopBlock(hook, () => live.pipe(MutableRef.get, Option.map(Struct.get('host'))))),
                        'classic.SubagentStop': (hook) => (hook === undefined ? undefined : dedupeStopBlock(hook, () => live.pipe(MutableRef.get, Option.map(Struct.get('host'))))),
                    }),
                ),
            ),
        ],
        tools: Record.map(Record.fromEntries(all.flatMap((item) => Record.toEntries(item.tools ?? {}))), ({ input, run, ...spec }): CompiledTool<Layer.Success<L | L2> | Provided> => {
            const decode = Schema.decodeUnknownEffect(input);
            return {
                spec: { ...spec, inputSchema: Tool.getJsonSchemaFromSchema(input) },
                run: (e, next) => Effect.flatMap(decode(Struct.omit(e, ['tool', 'tool_use_id', 'agentId', 'requestMeta'])), (decoded) => run(decoded, e, next)),
            };
        }),
        agents: Record.fromEntries(all.flatMap((item) => Record.toEntries(item.agents ?? {}))),
        live,
        observedTheme: MutableRef.make<ThemeObservation>([0, Option.none()]),
        ...Struct.pick(mod, ['band', 'render']),
    };
    const turnSteps = all.flatMap(({ hooks }) => Array.fromNullishOr(hooks?.['turn.step']));
    const registrations = {
        'session.start': () => {
            on('session.start', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'session.end': () => {
            on('session.end', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'session.receive': () => {
            on('session.receive', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'session.stop': () => {
            on('session.stop', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'session.attach': () => {
            on('session.attach', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'session.detach': () => {
            on('session.detach', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'session.state': () => {
            on('session.state', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'plugin.register': () => {
            on('plugin.register', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'turn.start': () => {
            on('turn.start', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'turn.complete': () => {
            on('turn.complete', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'agent.offer': () => {
            on('agent.offer', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'agent.spawn': () => {
            on('agent.spawn', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'agent.report': () => {
            on('agent.report', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'tool.describe': () => {
            on('tool.describe', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'tool.offer': () => {
            on('tool.offer', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'tool.check': () => {
            on('tool.check', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'tool.judge': () => {
            on('tool.judge', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.submit': () => {
            on('prompt.submit', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.section': () => {
            on('prompt.section', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.context': () => {
            on('prompt.context', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.attachment': () => {
            on('prompt.attachment', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.edit': () => {
            on('prompt.edit', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.change': () => {
            on('prompt.change', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.compose': () => {
            on('prompt.compose', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.fill': () => {
            on('prompt.fill', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.paint': () => {
            on('prompt.paint', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'prompt.suggest': () => {
            on('prompt.suggest', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'skill.prompt': () => {
            on('skill.prompt', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.focus': () => {
            on('ui.focus', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.scroll': () => {
            on('ui.scroll', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.tip': () => {
            on('ui.tip', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.offer': () => {
            on('ui.offer', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.message': () => {
            on('ui.message', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.fault': () => {
            on('ui.fault', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'classic.Stop': () => {
            on('classic.Stop', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'classic.SubagentStop': () => {
            on('classic.SubagentStop', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'classic.Notification': () => {
            on('classic.Notification', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'classic.StopFailure': () => {
            on('classic.StopFailure', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'classic.PostCompact': () => {
            on('classic.PostCompact', ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'session.compact': () => {
            on('session.compact', { messages: {} }, ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'agent.register': () => {
            on('agent.register', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serveHook($, { state, e, next }))).catch(recoverHook);
        },
        'tool.call': () => {
            on('tool.call', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serveHook($, { state, e, next }))).catch(recoverHook);
        },
        'ui.press': () => {
            on('ui.press', { plugin: '*' }, ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.input': () => {
            on('ui.input', { plugin: '*' }, ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
        'ui.select': () => {
            on('ui.select', { plugin: '*' }, ($, e, next) => serveHook($, { state, e, next })).catch(recoverHook);
        },
    } satisfies Record<HookEventName, () => void>;
    Record.keys(registrations)
        .filter((event) => state.tables.some((table) => table[event] !== undefined))
        .forEach((event) => {
            registrations[event]();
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
                    const scope = await runtime.runPromise(Scope.make());
                    const close = Scope.close(scope, Exit.void);
                    const pulled = Channel.contextWith((context: Context.Context<Layer.Success<L | L2> | Provided>) =>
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
                    const cached = await runtime.runPromise(Channel.toPullScoped(pulled, scope).pipe(Effect.cached));
                    const read = cached.pipe(
                        Effect.flatten,
                        Effect.map((value): IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>> => ({ done: false, value })),
                        Pull.catchDone((value) => Effect.succeed<IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>>>({ done: true, value })),
                        Effect.onExit((exit) => Effect.when(close, Effect.succeed(Exit.isFailure(exit) || exit.value.done === true))),
                    );
                    const generator: AsyncGenerator<Chunk<'turn.step'>, EventResult<'turn.step'>> = {
                        next: () => runHook(runtime, read, next.signal),
                        return: (value): Promise<IteratorResult<Chunk<'turn.step'>, EventResult<'turn.step'>>> => Promise.all([runtime.runPromise(close), value]).then(([, held]) => ({ done: true, value: held })),
                        throw: (cause: unknown) => runtime.runPromise(Effect.andThen(close, Effect.die(cause))),
                        [Symbol.asyncIterator]: () => generator,
                        [Symbol.asyncDispose]: () => runtime.runPromise(close),
                    };
                    return yield* generator;
                });
            },
        },
        {
            enabled: !Record.isEmptyReadonlyRecord(state.tools),
            register: () => {
                on('tool.run', { tool: new RegExp(`^(?:mcp__(?:(?!__)[^])+__)?(?:${Record.keys(state.tools).map(RegExp.escape).join('|')})$`, 'u') }, ($, e, next) =>
                    serveHook($, {
                        state,
                        e,
                        next,
                        tables: [
                            {
                                'tool.run': Effect.fnUntraced(function* (input, onward) {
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
                        ],
                    }),
                ).catch(($, e, next) => failHook($, { e, next, fallback: { deny: `${e.tool} hook failed: ${next.error.kind}` } }));
            },
        },
        {
            enabled: !Record.isEmptyReadonlyRecord(state.agents),
            register: () => {
                on('agent.offer', { agent: new RegExp(`^(?:[^:]+:)?(?:${Record.keys(state.agents).map(RegExp.escape).join('|')})$`, 'u') }, ($, e, next) =>
                    serveHook($, {
                        state,
                        e,
                        next,
                        tables: [
                            {
                                'agent.offer': Effect.fnUntraced(function* (input, onward) {
                                    const { plugin } = yield* Engine;
                                    return yield* Option.match(findDeclared(plugin.agents, state.agents, input.agent), {
                                        onNone: () => onward(input),
                                        onSome: ([, { isOffered }]) => (isOffered || onward.origin.plugin === plugin.name ? onward(input) : Effect.succeed({ isOffered: false })),
                                    });
                                }),
                            },
                        ],
                    }),
                ).catch(($, e, next) => failHook($, { e, next, fallback: { isOffered: false } }));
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
