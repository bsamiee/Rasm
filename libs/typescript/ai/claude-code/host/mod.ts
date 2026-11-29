import type { Args, Caught, Chunk, EngineInterface, EventName, EventResult, Frozen, Next, On, RenderElement, RenderInput, StreamingEventName, ToolCallResult, ToolSpec, TurnStepInput, TurnStepResult } from 'claude-code';
import { Array, Channel, Effect, type FileSystem, HashSet, Layer, ManagedRuntime, MutableRef, Option, type Path, type PlatformError, Predicate, PubSub, Record, Ref, Schema, Struct, SubscriptionRef } from 'effect';
import { Tool as AiTool } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import type { KeyValueStore } from 'effect/persistence';
import type { ChildProcessSpawner } from 'effect/process';
import { blockOnce, dispatch, type Hook, type Proceed, route, settle, stream, type StreamHook } from '#/host/dispatch';
import { makeEngine, makePlugin } from '#/host/engine';
import { platform } from '#/host/platform';
import { closePane, drawComponent, follow, lower, type Mounted, makeDraft, makePanes, makePlaced, makeTheme, observe, pointer, record } from '#/host/ui';
import { Engine, Plugin } from '#/session/engine';
import { Ledger } from '#/session/ledger';
import type { Render } from '#/ui/render';
import { Draft, Panes, Placed, Theme } from '#/ui/screen';

// --- [TYPES] ---------------------------------------------------------------------------

type Table<R, F> = { readonly [N in Exclude<EventName, StreamingEventName>]?: Hook<N, R, F> };
type Provided = Engine | Ledger | Draft | Panes | Placed | Plugin | Theme | FileSystem.FileSystem | KeyValueStore.KeyValueStore | ChildProcessSpawner.ChildProcessSpawner | Path.Path;
interface Mod<A, E, F, S = never> {
    readonly layer: Layer.Layer<A, E, Provided>;
    readonly hooks: Pick<Table<A | Provided, F>, keyof ReturnType<typeof registerHooks>> & { readonly 'turn.step'?: StreamHook<'turn.step', A | Provided, F> };
    readonly tools?: Record.ReadonlyRecord<string, Tool<A | Provided, F>>;
    readonly agents?: Record.ReadonlyRecord<string, Agent>;
    readonly band?: { readonly press: (key: string) => Effect.Effect<unknown, F, A | Provided> };
    readonly render?: Render<S, A | Provided, F>;
}
interface Instance<A, E, F, S = never> {
    readonly layer: Layer.Layer<A, E, Provided>;
    readonly tables: readonly Table<A | Provided, F | PlatformError.PlatformError>[];
    readonly tools: Record.ReadonlyRecord<string, Tool<A | Provided, F>>;
    readonly agents: Record.ReadonlyRecord<string, Agent>;
    readonly live: MutableRef.MutableRef<Option.Option<ManagedRuntime.ManagedRuntime<A | Provided, E | PlatformError.PlatformError>>>;
    readonly turns: Parameters<typeof makeEngine>[1];
    readonly theme: Parameters<typeof makeTheme>[1];
    readonly placed: Parameters<typeof makePlaced>[1];
    readonly render: Mounted<S, A | Provided, F>;
    readonly band: Option.Option<NonNullable<Mod<A, E, F, S>['band']> & { readonly rows: Option.Option.Value<Parameters<typeof makeEngine>[2]> }>;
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

function start<A, E, F, S>($: EngineInterface, instance: Instance<A, E, F, S>) {
    return Option.getOrElse(MutableRef.get(instance.live), () => {
        const made = instance.render.pipe(
            follow,
            Layer.provideMerge(instance.layer),
            Layer.provideMerge(
                Layer.mergeAll(
                    Layer.effect(Engine, makeEngine($, instance.turns, Option.map(instance.band, Struct.get('rows')))),
                    Ledger.layer,
                    Layer.succeed(Draft)(makeDraft($)),
                    Layer.succeed(Panes)(makePanes($, instance.render)),
                    Layer.succeed(Placed)(makePlaced($, instance.placed)),
                    Layer.effect(Plugin, makePlugin($, instance.tools, instance.agents)),
                    Layer.succeed(Theme)(makeTheme($, instance.theme)),
                ),
            ),
            Layer.provideMerge(platform($)),
            ManagedRuntime.make,
        );
        MutableRef.set(instance.live, Option.some(made));
        made.runPromise(Effect.void).catch(() => {
            MutableRef.compareAndSet(instance.live, Option.some(made), Option.none());
            return made.dispose();
        });
        return made;
    });
}

function serve<A, E, F, S, N extends Exclude<EventName, StreamingEventName>>(
    $: EngineInterface,
    instance: Instance<A, E, F, S>,
    e: Frozen<Args<N>>,
    next: ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, 'budget' | 'event' | 'origin' | 'signal'>,
    tables: readonly { readonly [K in N]?: Hook<K, A | Provided, F | PlatformError.PlatformError> }[] = instance.tables,
) {
    return settle(start($, instance), dispatch(tables, e, next), next.signal);
}

function drawBand<A, E, F, S>($: EngineInterface, instance: Instance<A, E, F, S>, e: Frozen<RenderInput<'AbovePrompt'>>, next: (e: Frozen<RenderInput<'AbovePrompt'>>) => Promise<RenderElement>) {
    return Option.match(
        instance.band.pipe(
            Option.filter(() => !e.props.hasSurvey),
            Option.map(({ rows, press }) =>
                rows.pipe(
                    Ref.getUnsafe,
                    Record.values,
                    Array.flatMap(Record.toEntries),
                    Array.map(([key, label]) => ({ _tag: 'Button', key, label, onPress: () => Effect.forkDetach(Effect.catchCause(press(key), (cause) => Effect.logWarning('press failed', cause).pipe(Effect.annotateLogs({ key })))) }) as const),
                ),
            ),
            Option.filter((children) => Array.isReadonlyArrayNonEmpty(children)),
        ),
        { onNone: () => next(e), onSome: (children) => lower($.ui.resolve(e), () => start($, instance), { _tag: 'Box', flexDirection: 'column', children }) },
    );
}

function recover<E, R>($: EngineInterface, e: E, next: ((e: E) => R) & Caught & Pick<Next, 'event' | 'signal'>) {
    const subject = Predicate.hasProperty(e, 'tool') && Predicate.isString(e.tool) ? `${next.event}:${e.tool}` : next.event;
    if (!next.signal.aborted) {
        $.ui.log([`${subject} hook failed`, next.error.kind, next.error.message].filter(Predicate.isString).join(': '), { to: 'debug' });
    }
    return next(e);
}

function registerHooks<A, E, F, S>(on: On, instance: Instance<A, E, F, S>) {
    const registrations = {
        'session.start': () => {
            on('session.start', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'session.end': () => {
            on('session.end', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'session.compact': () => {
            on('session.compact', { messages: {} }, ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'session.receive': () => {
            on('session.receive', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'session.stop': () => {
            on('session.stop', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'plugin.register': () => {
            on('plugin.register', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'turn.start': () => {
            on('turn.start', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'turn.complete': () => {
            on('turn.complete', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'agent.register': () => {
            on('agent.register', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serve($, instance, e, next))).catch(recover);
        },
        'agent.offer': () => {
            on('agent.offer', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'agent.spawn': () => {
            on('agent.spawn', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'agent.report': () => {
            on('agent.report', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'tool.describe': () => {
            on('tool.describe', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'tool.check': () => {
            on('tool.check', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'tool.call': () => {
            on('tool.call', ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : serve($, instance, e, next))).catch(recover);
        },
        'prompt.submit': () => {
            on('prompt.submit', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'prompt.section': () => {
            on('prompt.section', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'prompt.context': () => {
            on('prompt.context', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'prompt.attachment': () => {
            on('prompt.attachment', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'skill.prompt': () => {
            on('skill.prompt', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'prompt.fill': () => {
            on('prompt.fill', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'prompt.paint': () => {
            on('prompt.paint', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'prompt.suggest': () => {
            on('prompt.suggest', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'ui.press': () => {
            on('ui.press', { plugin: '*' }, ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'ui.input': () => {
            on('ui.input', { plugin: '*' }, ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'ui.select': () => {
            on('ui.select', { plugin: '*' }, ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'ui.focus': () => {
            on('ui.focus', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'ui.scroll': () => {
            on('ui.scroll', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'classic.Stop': () => {
            on('classic.Stop', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'classic.SubagentStop': () => {
            on('classic.SubagentStop', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'classic.Notification': () => {
            on('classic.Notification', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
        'classic.StopFailure': () => {
            on('classic.StopFailure', ($, e, next) => serve($, instance, e, next)).catch(recover);
        },
    };
    Record.keys(registrations)
        .filter((event) => instance.tables.some((table) => table[event] !== undefined))
        .forEach((event) => {
            registrations[event]();
        });
    return registrations;
}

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
        on('ui.pointer', ($, e, next) => pointer(instance.render, e, next, () => start($, instance))).catch(recover);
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

export { type Agent, host, type Mod, reply, Tool };
