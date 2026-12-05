import type { Args, Chunk, EngineInterface, Frozen, On, PaneOpenArgs, RenderComponent, RenderElement, RenderInput, RenderPropsOf, ThemeScene, ToolCallResult, ToolSpec, TurnStepInput, TurnStepResult, UiPointerInput } from 'claude-code';
import { Array, Channel, Effect, HashSet, Layer, MutableRef, Option, type PlatformError, Record, Ref, Schema, type Stream, Struct, SubscriptionRef } from 'effect';
import { Tool as AiTool } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import type { Element } from '#/element';
import { blockOnce, type Proceed, route, settle, stream, type StreamHook } from '#/host/dispatch';
import { drawBand, type Instance, type Provided, recover, registerHooks, serve, start, type Table } from '#/host/register';

// --- [TYPES] ---------------------------------------------------------------------------

type Row<C extends RenderComponent, S, R, F> = (e: Frozen<RenderInput<C>>, state: S, next: (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, PlatformError.PlatformError>) => Effect.Effect<Element<R> | RenderElement, F | PlatformError.PlatformError, R>;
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

function host<A, E, F extends Error | { readonly _tag: string }, S = never, const M extends readonly Pick<Mod<never, Error, F>, 'layer'>[] = []>(on: On, mod: Mod<A, E, F, S>, ...mods: M & { readonly [K in keyof M]: Omit<Mod<Layer.Success<M[K]['layer']>, Layer.Error<M[K]['layer']>, F>, 'band' | 'render'> }) {
    const all: readonly Omit<Mod<A | Layer.Success<M[number]['layer']>, unknown, F, S>, 'layer'>[] = [mod, ...mods];
    const blocked: Parameters<typeof blockOnce>[1] = Ref.makeUnsafe(HashSet.empty());
    const instance: Instance<A | Layer.Success<M[number]['layer']>, E | Layer.Error<M[number]['layer']>, F, S> = {
        layer: Layer.mergeAll(mod.layer, ...mods.map((each): M[number]['layer'] => each.layer)),
        tables: [
            {
                'session.start': (e, next) => next(e),
                'session.end': (e, next) =>
                    Effect.ensuring(next(e), Effect.all([SubscriptionRef.set(instance.turns, HashSet.empty()), Ref.set(blocked, HashSet.empty()), Effect.suspend(() => Option.match(MutableRef.getAndSet(instance.live, Option.none()), { onNone: () => Effect.void, onSome: ({ runtime }) => runtime.disposeEffect }))])),
                'session.compact': (e, next) =>
                    Effect.tap(next(e), (result) => {
                        const active = MutableRef.get(instance.live);
                        return Option.isSome(active) && e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined ? active.value.ui.compact : Effect.void;
                    }),
                'turn.start': (e, next) => Effect.andThen(SubscriptionRef.update(instance.turns, HashSet.add(Option.fromUndefinedOr(e.agentId))), next(e)),
                'turn.complete': (e, next) => Effect.andThen(SubscriptionRef.update(instance.turns, HashSet.remove(Option.fromUndefinedOr(e.agentId))), next(e)),
            },
            ...all.map(({ hooks }) => Struct.evolve(hooks, { 'classic.Stop': (hook) => hook && blockOnce(hook, blocked), 'classic.SubagentStop': (hook) => hook && blockOnce(hook, blocked) })),
        ],
        tools: Record.fromEntries(all.flatMap(({ tools = {} }) => Record.toEntries(tools))),
        agents: Record.fromEntries(all.flatMap(({ agents = {} }) => Record.toEntries(agents))),
        live: MutableRef.make(Option.none()),
        turns: HashSet.empty<Option.Option<string>>().pipe(SubscriptionRef.make, Effect.runSync),
        observedTheme: Ref.makeUnsafe<Instance<A, E, F, S>['observedTheme'] extends Ref.Ref<infer T> ? T : never>([0, Option.none()]),
        render: Option.fromUndefinedOr(mod.render),
        band: Option.map(Option.fromUndefinedOr(mod.band), (pressed) => ({ ...pressed, rows: Ref.makeUnsafe({}) })),
    };
    const { matchers, hooks: bodies } = route(instance.tools, instance.agents);
    registerHooks(on, instance);
    on('theme.*', ($, e, next) => {
        const { plugin } = next.origin;
        return plugin === $.plugin.name
            ? next(e)
            : next(e).then((answer) =>
                  answer.deny === undefined
                      ? Effect.runSync(
                            Effect.as(
                                Ref.update(instance.observedTheme, ([rev]) => [rev + 1, next.is('theme.set', e) ? Option.some({ plugin, attributes: e }) : Option.none()] as const),
                                answer,
                            ),
                        )
                      : answer,
              );
    }).catch(recover);
    all.flatMap(({ hooks }) => Option.toArray(Option.fromUndefinedOr(hooks['turn.step']))).forEach((step) => {
        // @effect-diagnostics-next-line asyncFunction:off
        on('turn.step', async function* ($, e, next) {
            return yield* stream(e, next, step, start($, instance).runtime);
        });
    });
    if (!Record.isEmptyReadonlyRecord(instance.tools)) {
        on('tool.run', matchers['tool.run'], ($, e, next) => serve($, instance, e, next, [bodies])).catch(($, e, next) => (next.called ? recover($, e, next) : { deny: `${e.tool} hook failed: ${next.error.kind}` }));
    }
    if (!Record.isEmptyReadonlyRecord(instance.agents)) {
        on('agent.offer', matchers['agent.offer'], ($, e, next) => serve($, instance, e, next, [bodies])).catch(($, e, next) => (next.called ? recover($, e, next) : { isOffered: false }));
    }
    if (Option.isSome(instance.render)) {
        on('ui.render', { component: Struct.keys(Struct.omit(instance.render.value, ['state'])) }, ($, e, next) => {
            const active = start($, instance);
            return settle(active.runtime, active.ui.draw($.ui.resolve(e), e, next), next.signal);
        }).catch(recover);
    }
    if (Option.exists(instance.render, (table) => table.Backdrop !== undefined)) {
        on('ui.pointer', (_, e, next) => {
            const active = MutableRef.get(instance.live);
            return Option.isNone(active) ? next(e) : settle(active.value.runtime, active.value.ui.pointer(e, next), next.signal);
        }).catch(recover);
    }
    const paneRows = Option.flatMapNullishOr(instance.render, Struct.get('Pane'));
    if (Option.isSome(paneRows)) {
        on('ui.close', ($, e, next) => {
            if (paneRows.value[e.id]?.closes === undefined) {
                return next(e);
            }
            const active = start($, instance);
            return settle(active.runtime, active.ui.closePane(e, next), next.signal);
        }).catch(recover);
    }
    if (Option.isSome(instance.band)) {
        on('ui.render', { component: 'AbovePrompt' }, ($, e, next) => drawBand($, instance, e, next)).catch(recover);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Element } from '#/element';
export { type Agent, host, type Mod, type Render, reply, type Row, Tool };
