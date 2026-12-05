import type { Args, Chunk, EngineInterface, EventResult, Frozen, Next, StreamNext, ToolCallResult, ToolSpec, TurnStepResult } from 'claude-code';
import { Array, Cause, Channel, Effect, Formatter, Layer, Option, PlatformError, Predicate, Record, type Schema } from 'effect';
import type { Engine } from '#/engine';
import type { makePlatform } from '#/host/platform';
import type { makeUi } from '#/host/ui';
import type { Ledger } from '#/session/ledger';
import type { Ui } from '#/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Provided = Layer.Success<ReturnType<typeof makePlatform>> | Engine | Ui | Ledger;
type Failure = Error | { readonly _tag: string };
type Meta = 'budget' | 'signal' | 'origin';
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
    | 'skill.prompt'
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
type Proceed<N extends HookEventName | 'tool.run'> = ((input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, PlatformError.PlatformError>) & Pick<Next<N>, Meta>;
type Hook<N extends HookEventName, R> = (e: Frozen<Args<N>>, next: Proceed<N>) => Effect.Effect<EventResult<N>, Failure, R>;
type TurnStepNext = ((input: Frozen<Args<'turn.step'>>) => Channel.Channel<Chunk<'turn.step'>, Cause.UnknownError, EventResult<'turn.step'>>) &
    Pick<StreamNext<'turn.step'>, Meta> & {
        readonly reply: (result: Pick<TurnStepResult, 'answer' | 'toolUses'>) => Channel.Channel<Chunk<'turn.step'>, never, TurnStepResult>;
    };
type TurnStepHook<R> = (e: Frozen<Args<'turn.step'>>, next: TurnStepNext) => Channel.Channel<Chunk<'turn.step'>, Failure, EventResult<'turn.step'>, unknown, unknown, unknown, R>;
type HookTable<R> = { readonly [N in HookEventName]?: Hook<N, R> | undefined } & { readonly 'turn.step'?: TurnStepHook<R> | undefined };
interface ToolDefinition<D extends Schema.Decoder<unknown, R>, R> extends Omit<ToolSpec, 'name' | 'inputSchema'> {
    readonly input: D;
    run(input: NoInfer<D>['Type'], e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>): Effect.Effect<ToolCallResult, Failure, R>;
}
interface AgentDefinition extends Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> {
    readonly isOffered: boolean;
}
type ToolsFor<A> = Record.ReadonlyRecord<string, Schema.Decoder<unknown, NoInfer<A> | Provided>>;
interface Mod<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>> {
    readonly layer?: Layer.Layer<A, Failure, Provided>;
    readonly hooks?: HookTable<NoInfer<A> | Provided>;
    readonly tools?: { readonly [K in keyof T]: ToolDefinition<T[K], NoInfer<A> | Provided> };
    readonly agents?: Record.ReadonlyRecord<string, AgentDefinition>;
    readonly band?: Pick<NonNullable<Parameters<typeof makeUi<never, NoInfer<A> | Provided>>[1]['band']>, 'press'>;
    readonly render?: Parameters<typeof makeUi<S, NoInfer<A> | Provided>>[1]['render'];
}
type FirstMod<A, Extra, S, T extends ToolsFor<A | Extra>> = Omit<Mod<NoInfer<A> | NoInfer<Extra>, S, T>, 'layer'> & {
    readonly layer?: Layer.Layer<A, Failure, Provided>;
};
type ExtraMod<R, B = never, T extends ToolsFor<R | B> = ToolsFor<R | B>> = Omit<Mod<NoInfer<R> | NoInfer<B>, never, T>, 'band' | 'render' | 'layer'> & {
    readonly layer?: Layer.Layer<B, Failure, Provided>;
    readonly band?: never;
    readonly render?: never;
};
type CombinedMod<A, S> = Omit<Mod<A, S>, 'layer' | 'hooks'> & {
    readonly layer: Layer.Layer<A, Failure, Provided>;
    readonly hooks: Required<HookTable<NoInfer<A> | Provided>>;
};
type LayerInput = Layer.Layer<never, Failure, Provided>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const attachNextMeta = <F extends object>(fn: F, next: Pick<Next, Meta>) => Object.defineProperty(Object.assign(fn, { budget: next.budget, signal: next.signal, origin: next.origin }), 'budget', { get: () => next.budget });
const toPlatformError = (method: HookEventName) => (failure: Failure) => (PlatformError.isPlatformError(failure) ? failure : PlatformError.systemError({ _tag: 'Unknown', module: 'hook', method, description: Formatter.format(failure), cause: failure }));
const toUnknownError = (error: Failure) => (Cause.isUnknownError(error) ? error : new Cause.UnknownError(error, 'turn.step hook failed'));
const chainHook =
    <N extends HookEventName, R>(name: N, outer: Hook<N, R>, inner: Hook<N, R>): Hook<N, R> =>
    (e, next) =>
        Effect.flatMap(Effect.context<R>(), (context) => {
            const onward: Proceed<N> = attachNextMeta((input: Frozen<Args<N>>) => inner(input, next).pipe(Effect.provideContext(context), Effect.mapError(toPlatformError(name))), next);
            return outer(e, onward);
        });
const chainTurnStep =
    <R>(outer: TurnStepHook<R>, inner: TurnStepHook<R>): TurnStepHook<R> =>
    (e, next) =>
        Channel.unwrap(
            Effect.map(Effect.context<R>(), (context) => {
                const onward: TurnStepNext = Object.assign(
                    attachNextMeta((input: Frozen<Args<'turn.step'>>) => inner(input, next).pipe(Channel.provideContext(context), Channel.mapError(toUnknownError)), next),
                    { reply: next.reply },
                );
                return outer(e, onward);
            }),
        );
const mergeEvent = <N extends HookEventName, R>(tables: readonly { readonly [K in N]?: Hook<K, R> | undefined }[], name: N): Hook<N, R> | undefined =>
    Option.getOrUndefined(
        Array.reduce(
            Array.filter(
                tables.map((table) => table[name]),
                Predicate.isNotUndefined,
            ),
            Option.none<Hook<N, R>>(),
            (acc, hook) => Option.some(Option.match(acc, { onNone: () => hook, onSome: (outer) => chainHook(name, outer, hook) })),
        ),
    );
const mergeTurnStep = <R>(tables: readonly HookTable<R>[]): TurnStepHook<R> | undefined =>
    Option.getOrUndefined(
        Array.reduce(
            Array.filter(
                tables.map((table) => table['turn.step']),
                Predicate.isNotUndefined,
            ),
            Option.none<TurnStepHook<R>>(),
            (acc, hook) => Option.some(Option.match(acc, { onNone: () => hook, onSome: (outer) => chainTurnStep(outer, hook) })),
        ),
    );
const mergeHooks = <R>(tables: readonly HookTable<R>[]): Required<HookTable<R>> => ({
    'session.start': mergeEvent(tables, 'session.start'),
    'session.end': mergeEvent(tables, 'session.end'),
    'session.compact': mergeEvent(tables, 'session.compact'),
    'session.receive': mergeEvent(tables, 'session.receive'),
    'session.stop': mergeEvent(tables, 'session.stop'),
    'session.attach': mergeEvent(tables, 'session.attach'),
    'session.detach': mergeEvent(tables, 'session.detach'),
    'session.state': mergeEvent(tables, 'session.state'),
    'plugin.register': mergeEvent(tables, 'plugin.register'),
    'turn.start': mergeEvent(tables, 'turn.start'),
    'turn.complete': mergeEvent(tables, 'turn.complete'),
    'turn.step': mergeTurnStep(tables),
    'agent.register': mergeEvent(tables, 'agent.register'),
    'agent.offer': mergeEvent(tables, 'agent.offer'),
    'agent.spawn': mergeEvent(tables, 'agent.spawn'),
    'agent.report': mergeEvent(tables, 'agent.report'),
    'tool.describe': mergeEvent(tables, 'tool.describe'),
    'tool.offer': mergeEvent(tables, 'tool.offer'),
    'tool.check': mergeEvent(tables, 'tool.check'),
    'tool.judge': mergeEvent(tables, 'tool.judge'),
    'tool.call': mergeEvent(tables, 'tool.call'),
    'prompt.submit': mergeEvent(tables, 'prompt.submit'),
    'prompt.section': mergeEvent(tables, 'prompt.section'),
    'prompt.context': mergeEvent(tables, 'prompt.context'),
    'prompt.attachment': mergeEvent(tables, 'prompt.attachment'),
    'prompt.edit': mergeEvent(tables, 'prompt.edit'),
    'prompt.change': mergeEvent(tables, 'prompt.change'),
    'prompt.compose': mergeEvent(tables, 'prompt.compose'),
    'prompt.fill': mergeEvent(tables, 'prompt.fill'),
    'prompt.paint': mergeEvent(tables, 'prompt.paint'),
    'prompt.suggest': mergeEvent(tables, 'prompt.suggest'),
    'skill.prompt': mergeEvent(tables, 'skill.prompt'),
    'ui.press': mergeEvent(tables, 'ui.press'),
    'ui.input': mergeEvent(tables, 'ui.input'),
    'ui.select': mergeEvent(tables, 'ui.select'),
    'ui.focus': mergeEvent(tables, 'ui.focus'),
    'ui.scroll': mergeEvent(tables, 'ui.scroll'),
    'ui.tip': mergeEvent(tables, 'ui.tip'),
    'ui.offer': mergeEvent(tables, 'ui.offer'),
    'ui.message': mergeEvent(tables, 'ui.message'),
    'ui.fault': mergeEvent(tables, 'ui.fault'),
    'classic.Stop': mergeEvent(tables, 'classic.Stop'),
    'classic.SubagentStop': mergeEvent(tables, 'classic.SubagentStop'),
    'classic.Notification': mergeEvent(tables, 'classic.Notification'),
    'classic.StopFailure': mergeEvent(tables, 'classic.StopFailure'),
    'classic.PostCompact': mergeEvent(tables, 'classic.PostCompact'),
});

function combine<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>>(first: Mod<A, S, T>): CombinedMod<A, S>;
function combine<A = never, B = never, S = never, T extends ToolsFor<A | B> = ToolsFor<A | B>, T2 extends ToolsFor<A | B> = ToolsFor<A | B>>(first: FirstMod<A, B, S, T>, second: ExtraMod<A, B, T2>): CombinedMod<A | B, S>;
function combine<A = never, B = never, C = never, S = never, T extends ToolsFor<A | B | C> = ToolsFor<A | B | C>, T2 extends ToolsFor<A | B | C> = ToolsFor<A | B | C>, T3 extends ToolsFor<A | B | C> = ToolsFor<A | B | C>>(
    first: FirstMod<A, B | C, S, T>,
    second: ExtraMod<A | C, B, T2>,
    third: ExtraMod<A | B, C, T3>,
): CombinedMod<A | B | C, S>;
function combine<A = never, B = never, C = never, D = never, S = never, T extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>, T2 extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>, T3 extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>, T4 extends ToolsFor<A | B | C | D> = ToolsFor<A | B | C | D>>(
    first: FirstMod<A, B | C | D, S, T>,
    second: ExtraMod<A | C | D, B, T2>,
    third: ExtraMod<A | B | D, C, T3>,
    fourth: ExtraMod<A | B | C, D, T4>,
): CombinedMod<A | B | C | D, S>;
function combine<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    first: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...rest: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2; readonly band?: never; readonly render?: never })[]
): CombinedMod<Layer.Success<L | L2>, S>;
function combine<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    first: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...rest: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2; readonly band?: never; readonly render?: never })[]
): CombinedMod<Layer.Success<L | L2>, S> {
    const tailLayers = rest.map((item): L2 | Layer.Layer<never> => item.layer ?? Layer.empty);
    const layer = Layer.mergeAll(first.layer ?? Layer.empty, ...tailLayers);
    const hookTables: readonly HookTable<Layer.Success<L | L2> | Provided>[] = Array.filter([first.hooks, ...rest.map((item) => item.hooks)], Predicate.isNotUndefined);
    const hooks = mergeHooks(hookTables);
    const tools: Record.ReadonlyRecord<string, ToolDefinition<Schema.Decoder<unknown, Layer.Success<L | L2> | Provided>, Layer.Success<L | L2> | Provided>> = Record.fromEntries([first.tools, ...rest.map((item) => item.tools)].flatMap((declared) => (declared === undefined ? [] : Record.toEntries(declared))));
    const agents = Record.fromEntries([first.agents, ...rest.map((item) => item.agents)].flatMap((declared) => (declared === undefined ? [] : Record.toEntries(declared))));
    return {
        layer,
        hooks,
        ...(Record.isEmptyReadonlyRecord(tools) ? {} : { tools }),
        ...(Record.isEmptyReadonlyRecord(agents) ? {} : { agents }),
        ...(first.band === undefined ? {} : { band: first.band }),
        ...(first.render === undefined ? {} : { render: first.render }),
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mod = { combine } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mod };
