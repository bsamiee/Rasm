import type { Args, Frozen } from 'claude-code';
import { Array, Cause, Channel, type Context, Effect, Layer, Predicate, Record } from 'effect';
import { Hooks } from '#/host/hooks';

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
type Mod<A = never, S = never, T extends ToolsFor<A> = ToolsFor<A>> = Hooks<HookEventName, A, never, S, T>['Mod'];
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
const mergeEvent = <N extends HookEventName, R>(tables: readonly { readonly [K in N]?: Hook<K, R> | undefined }[], name: N): Hook<N, R> | undefined => {
    const hooks: readonly Hook<N, R>[] = tables.map((table) => table[name]).filter(Predicate.isNotUndefined);
    return Array.isReadonlyArrayNonEmpty(hooks) ? hooks.reduce((outer, hook) => chainHook(name, outer, hook)) : undefined;
};
const mergeTurnStep = <R>(tables: readonly HookTable<R>[]): TurnStepHook<R> | undefined => {
    const hooks = tables.map((table) => table['turn.step']).filter(Predicate.isNotUndefined);
    return Array.isReadonlyArrayNonEmpty(hooks) ? hooks.reduce((outer, hook) => chainTurnStep(outer, hook)) : undefined;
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
    ...rest: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): CombinedMod<Layer.Success<L | L2>, S>;
function combine<L extends LayerInput = Layer.Layer<never>, L2 extends LayerInput = Layer.Layer<never>, S = never>(
    first: Omit<Mod<Layer.Success<L | L2>, S>, 'layer'> & { readonly layer?: L },
    ...rest: readonly (Omit<Mod<Layer.Success<L | L2>, never>, 'band' | 'render' | 'layer'> & { readonly layer?: L2 })[]
): CombinedMod<Layer.Success<L | L2>, S> {
    const tailLayers = rest.map((item): L2 | Layer.Layer<never> => item.layer ?? Layer.empty);
    const layer = Layer.mergeAll(first.layer ?? Layer.empty, ...tailLayers);
    const hookTables: readonly HookTable<Layer.Success<L | L2> | Provided>[] = Array.filter([first.hooks, ...rest.map((item) => item.hooks)], Predicate.isNotUndefined);
    const hooks = mergeHooks(hookTables);
    const tools: Record.ReadonlyRecord<string, Hooks<HookEventName, Layer.Success<L | L2> | Provided>['ToolDefinition']> = Record.fromEntries([first.tools, ...rest.map((item) => item.tools)].flatMap((declared) => (declared === undefined ? [] : Record.toEntries(declared))));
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
