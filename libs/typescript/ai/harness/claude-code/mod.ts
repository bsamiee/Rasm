import type { Args, Chunk, ElementChildren, ElementName, Elements, EngineInterface, Frozen, On, PaneOpenArgs, RenderChildren, RenderComponent, RenderElement, RenderInput, RenderPropsOf, RenderSurface, ThemeScene, ToolCallResult, ToolSpec, TurnStepInput, TurnStepResult, UiPointerInput } from 'claude-code';
import { Array, Channel, Effect, HashSet, Layer, MutableRef, Option, type PlatformError, PubSub, Record, Ref, Schema, type Stream, Struct, SubscriptionRef } from 'effect';
import { Tool as AiTool } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { blockOnce, type Proceed, route, stream, type StreamHook } from '#/host/dispatch';
import { drawBand, type Instance, type Provided, recover, registerHooks, serve, start, type Table } from '#/host/register';
import { closePane, drawComponent, observe, pointer, record } from '#/host/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Props<N extends ElementName> = Parameters<{ [S in RenderSurface]: N extends keyof Elements[S] ? Elements[S][N] : never }[RenderSurface]>[0];
type Child<R, F> = Element<R, F> | Exclude<RenderChildren, readonly RenderChildren[]>;
type Element<R = never, F = never> = {
    readonly [N in ElementName]: { readonly _tag: N } & {
        readonly [K in keyof Props<N>]: K extends keyof ElementChildren ? Child<R, F> | readonly Child<R, F>[] : NonNullable<Props<N>[K]> extends (...args: infer A) => unknown ? (...args: A) => Effect.Effect<unknown, F, R> : Props<N>[K];
    };
}[ElementName];
type Row<C extends RenderComponent, S, R, F> = (e: Frozen<RenderInput<C>>, state: S, next: (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, PlatformError.PlatformError>) => Effect.Effect<Element<R, F> | RenderElement, F | PlatformError.PlatformError, R>;
type Render<S, R, F> = { readonly [C in Exclude<RenderComponent, 'Backdrop' | 'Pane'>]?: Row<C, S, R, F> } & {
    readonly state: Stream.Stream<S, F, R>;
    readonly Backdrop?: Record.ReadonlyRecord<ThemeScene['scene'], { readonly draw: Row<'Backdrop', S, R, F>; readonly pointer?: (e: Frozen<UiPointerInput>, state: S) => Effect.Effect<unknown, F, R> }>;
    readonly Pane?: Record.ReadonlyRecord<PaneOpenArgs['id'], Omit<PaneOpenArgs, 'id'> & { readonly draw: Row<'Pane', S, R, F>; readonly closes?: Effect.Effect<boolean, F, R> }>;
};
interface Mod<A, E, F, S = never> {
    readonly layer: Layer.Layer<A, E, Provided>;
    readonly hooks: Pick<Table<A | Provided, F>, keyof ReturnType<typeof registerHooks>> & { readonly 'turn.step'?: StreamHook<'turn.step', A | Provided, F> };
    readonly tools?: Record.ReadonlyRecord<string, Tool<A | Provided, F>>;
    readonly agents?: Record.ReadonlyRecord<string, Agent>;
    readonly band?: { readonly press: (key: string) => Effect.Effect<unknown, F, A | Provided> };
    readonly render?: Render<S, A | Provided, F>;
}

// --- [MODELS] --------------------------------------------------------------------------

interface Tool<R, F> extends Omit<ToolSpec, 'name'> {
    readonly run: (e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<ToolCallResult, F | Schema.SchemaError | PlatformError.PlatformError, R>;
}
interface Agent extends Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> {
    readonly isOffered: boolean;
}

const Tool = <S extends Schema.Decoder<unknown>, R, F>(
    input: S,
    { run, ...spec }: Omit<ToolSpec, 'name' | 'inputSchema'> & { readonly run: (input: S['Type'], e: Frozen<Args<'tool.run'>>, next: Proceed<'tool.run'>) => Effect.Effect<ToolCallResult, F | PlatformError.PlatformError, R> },
): Tool<R | S['DecodingServices'], F> => {
    const decode = Schema.decodeUnknownEffect(input);
    return { ...spec, inputSchema: AiTool.getJsonSchemaFromSchema(input), run: (e, next) => Effect.flatMap(decode(e), (decoded) => run(decoded, e, next)) };
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const reply = (e: Frozen<TurnStepInput>, { answer, toolUses }: Pick<TurnStepResult, 'answer' | 'toolUses'>) => {
    const text = answer === '' ? [] : [{ kind: 'text', index: 0, text: answer } as const];
    const stopReason = Array.isReadonlyArrayNonEmpty(toolUses) ? 'tool_use' : 'end_turn';
    return Channel.fromIterable<Chunk<'turn.step'>, TurnStepResult>({
        *[Symbol.iterator]() {
            yield* text;
            yield* toolUses.flatMap(
                ({ name, input }, at) =>
                    [
                        { kind: 'tool', index: text.length + at, id: `toolu_${SecureRandom.uuidV7Unsafe().replaceAll('-', '')}`, name },
                        { kind: 'input', index: text.length + at, json: JSON.stringify(input) },
                    ] as const,
            );
            yield { kind: 'stop', stopReason, usage: null } as const;
            return { turnId: e.turnId, index: e.index, answer, toolUses, stopReason, usage: null };
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function host<A, E, F, S = never, const M extends readonly Pick<Mod<never, Error, F>, 'layer'>[] = []>(on: On, mod: Mod<A, E, F, S>, ...mods: M & { readonly [K in keyof M]: Omit<Mod<Layer.Success<M[K]['layer']>, Layer.Error<M[K]['layer']>, F>, 'band' | 'render'> }) {
    const all: readonly Omit<Mod<A | Layer.Success<M[number]['layer']>, unknown, F, S>, 'layer'>[] = [mod, ...mods];
    const blocked: Parameters<typeof blockOnce>[1] = Ref.makeUnsafe(HashSet.empty());
    const instance: Instance<A | Layer.Success<M[number]['layer']>, E | Layer.Error<M[number]['layer']>, F, S> = {
        layer: Layer.mergeAll(mod.layer, ...mods.map((each): M[number]['layer'] => each.layer)),
        tables: [
            {
                'session.start': (e, next) => next(e),
                'session.end': (e, next) =>
                    Effect.ensuring(
                        next(e),
                        Effect.all([
                            SubscriptionRef.set(instance.turns, HashSet.empty()),
                            SubscriptionRef.set(instance.placed, {}),
                            Ref.set(blocked, HashSet.empty()),
                            Effect.suspend(() => Option.match(MutableRef.getAndSet(instance.live, Option.none()), { onNone: () => Effect.void, onSome: (made) => made.disposeEffect })),
                        ]),
                    ),
                'session.compact': (e, next) => Effect.tap(next(e), (result) => Effect.when(SubscriptionRef.update(instance.placed, Record.filter(Struct.get('fullscreen'))), Effect.succeed(e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined))),
                'turn.start': (e, next) => Effect.andThen(SubscriptionRef.update(instance.turns, HashSet.add(Option.fromUndefinedOr(e.agentId))), next(e)),
                'turn.complete': (e, next) => Effect.andThen(SubscriptionRef.update(instance.turns, HashSet.remove(Option.fromUndefinedOr(e.agentId))), next(e)),
            },
            ...all.map(({ hooks }) => Struct.evolve(hooks, { 'classic.Stop': (hook) => hook && blockOnce(hook, blocked), 'classic.SubagentStop': (hook) => hook && blockOnce(hook, blocked) })),
        ],
        tools: Record.fromEntries(all.flatMap(({ tools = {} }) => Record.toEntries(tools))),
        agents: Record.fromEntries(all.flatMap(({ agents = {} }) => Record.toEntries(agents))),
        live: MutableRef.make(Option.none()),
        turns: HashSet.empty<Option.Option<string>>().pipe(SubscriptionRef.make, Effect.runSync),
        theme: Ref.makeUnsafe(Option.none()),
        placed: Effect.runSync(SubscriptionRef.make({})),
        render: Option.map(Option.fromUndefinedOr(mod.render), (table) => ({ ...table, latest: Ref.makeUnsafe(Option.none()), drawn: Effect.runSync(PubSub.unbounded<string>()) })),
        band: Option.map(Option.fromUndefinedOr(mod.band), (pressed) => ({ ...pressed, rows: Ref.makeUnsafe({}) })),
    };
    const { matchers, hooks: bodies } = route(instance.tools, instance.agents);
    registerHooks(on, instance);
    on('theme.*', ($, e, next) => observe($, instance.theme, e, next)).catch(recover);
    all.flatMap(({ hooks }) => Option.toArray(Option.fromUndefinedOr(hooks['turn.step']))).forEach((step) => {
        // @effect-diagnostics-next-line asyncFunction:off
        on('turn.step', async function* ($, e, next) {
            return yield* stream(e, next, step, start($, instance));
        });
    });
    if (!Record.isEmptyReadonlyRecord(instance.tools)) {
        on('tool.run', matchers['tool.run'], ($, e, next) => serve($, instance, e, next, [bodies])).catch(($, e, next) => (next.called ? recover($, e, next) : { deny: `${e.tool} hook failed: ${next.error.kind}` }));
    }
    if (!Record.isEmptyReadonlyRecord(instance.agents)) {
        on('agent.offer', matchers['agent.offer'], ($, e, next) => serve($, instance, e, next, [bodies])).catch(($, e, next) => (next.called ? recover($, e, next) : { isOffered: false }));
    }
    if (Option.isSome(instance.render)) {
        on('ui.render', { component: Struct.keys(Struct.omit(instance.render.value, ['state', 'latest', 'drawn'])) }, ($, e, next) => {
            if (e.component === 'Placed') {
                record($, instance.placed, e);
            }
            return drawComponent($, instance.render, e, next, () => start($, instance));
        }).catch(recover);
    }
    if (Option.exists(instance.render, (table) => table.Backdrop !== undefined)) {
        on('ui.pointer', ($, e, next) => pointer($, instance.render, e, next, () => start($, instance))).catch(recover);
    }
    const paneRows = Option.flatMapNullishOr(instance.render, Struct.get('Pane'));
    if (Option.isSome(paneRows)) {
        on('ui.close', ($, e, next) => closePane(paneRows.value, e, next, () => start($, instance))).catch(recover);
    }
    if (Option.isSome(instance.band)) {
        on('ui.render', { component: 'AbovePrompt' }, ($, e, next) => drawBand($, instance, e, next)).catch(recover);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Agent, type Element, host, type Mod, type Render, reply, type Row, Tool };
