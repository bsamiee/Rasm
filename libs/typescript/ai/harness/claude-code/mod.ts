import type { Args, Frozen, ToolCallResult, ToolSpec } from 'claude-code';
import { Array, Cause, Channel, type Context, Effect, Layer, Predicate, Record, type Schema, Struct } from 'effect';
import { Hooks } from '#/host/hooks';
import type { makeUi } from '#/host/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Provided = Hooks['Provided'];
type Failure = Hooks['Failure'];
type HookEventName = Hooks['HookEventName'];
type Proceed<N extends HookEventName | 'tool.run'> = Hooks<N>['Proceed'];
type Hook<N extends HookEventName, R> = Hooks<N, R>['Hook'];
type TurnStepNext = Hooks['TurnStepNext'];
type TurnStepHook<R> = Hooks<HookEventName, R>['TurnStepHook'];
type HookTable<R> = Hooks<HookEventName, R>['ModHookTable'];
type ToolsFor<A> = Hooks<HookEventName, A>['ToolsFor'];
interface ToolDefinition<D extends Schema.Decoder<unknown, R>, R> extends Omit<ToolSpec, 'name' | 'inputSchema'> {
    readonly input: D;
    run(input: NoInfer<D>['Type'], e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>): Effect.Effect<ToolCallResult, Failure, R>;
}
interface Mod<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>> {
    readonly layer?: Layer.Layer<A, Failure, Provided>;
    readonly hooks?: HookTable<NoInfer<A> | Provided>;
    readonly tools?: { readonly [K in keyof T]: ToolDefinition<T[K], NoInfer<A> | Provided> };
    readonly agents?: Record.ReadonlyRecord<string, Hooks['AgentDefinition']>;
    readonly band?: Pick<NonNullable<Parameters<typeof makeUi<never, NoInfer<A> | Provided>>[1]['band']>, 'press'>;
    readonly render?: Parameters<typeof makeUi<S, NoInfer<A> | Provided>>[1]['render'];
}
type FirstMod<A, Extra, S, T extends ToolsFor<A | Extra>> = Hooks<HookEventName, A, Extra, S, T>['FirstMod'];
type ExtraMod<R, B = never, T extends ToolsFor<R | B> = ToolsFor<R | B>> = Hooks<HookEventName, R, B, never, T>['ExtraMod'];
type CombinedMod<A, S> = Omit<Mod<A, S>, 'layer' | 'hooks'> & {
    readonly layer: Layer.Layer<A, Failure, Provided>;
    readonly hooks: Required<HookTable<NoInfer<A> | Provided>>;
};
type LayerInput = Hooks['LayerInput'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const toUnknownError = (error: Failure) => (Cause.isUnknownError(error) ? error : new Cause.UnknownError(error, 'turn.step hook failed'));
const chainHook =
    <N extends HookEventName, R>(name: N, outer: Hook<N, R>, inner: Hook<N, R>): Hook<N, R> =>
    (e, next) =>
        Effect.contextWith((context: Context.Context<R>) => {
            const onward: Proceed<N> = Hooks.attachNextMeta((input: Frozen<Args<N>>) => inner(input, next).pipe(Effect.provideContext(context), Effect.mapError(Hooks.toPlatformError(name))), next);
            return outer(e, onward);
        });
const chainTurnStep =
    <R>(outer: TurnStepHook<R>, inner: TurnStepHook<R>): TurnStepHook<R> =>
    (e, next) =>
        Channel.contextWith((context: Context.Context<R>) => {
            const onward: TurnStepNext = Object.assign(
                Hooks.attachNextMeta((input: Frozen<Args<'turn.step'>>) => inner(input, next).pipe(Channel.provideContext(context), Channel.mapError(toUnknownError)), next),
                { reply: next.reply },
            );
            return outer(e, onward);
        });
const chainAll = <H>(hooks: readonly H[], chain: (outer: H, inner: H) => H) => (Array.isReadonlyArrayNonEmpty(hooks) ? hooks.reduce(chain) : undefined);
const mergeEvent = <N extends HookEventName, R>(tables: readonly { readonly [K in N]?: Hook<K, R> | undefined }[], name: N) => {
    const hooks: readonly Hook<N, R>[] = tables.map((table) => table[name]).filter(Predicate.isNotUndefined);
    return chainAll(hooks, (outer, inner) => chainHook(name, outer, inner));
};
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
    'turn.step': chainAll(tables.map((table) => table['turn.step']).filter(Predicate.isNotUndefined), chainTurnStep),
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
    ...rest: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): CombinedMod<Layer.Success<L | L2>, S>;
function combine<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    first: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...rest: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): CombinedMod<Layer.Success<L | L2>, S> {
    const mods = Array.prepend(rest, first);
    return {
        layer: Layer.mergeAll(...Array.map(mods, (item): L | L2 | Layer.Layer<never> => item.layer ?? Layer.empty)),
        hooks: mergeHooks(mods.map((item) => item.hooks).filter(Predicate.isNotUndefined)),
        tools: Record.fromEntries(mods.flatMap((item) => Record.toEntries(item.tools ?? {}))),
        agents: Record.fromEntries(mods.flatMap((item) => Record.toEntries(item.agents ?? {}))),
        ...Struct.pick(first, ['band', 'render']),
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mod = { combine } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mod };
