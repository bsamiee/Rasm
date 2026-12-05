import type { Args, Caught, EngineInterface, EventName, EventResult, Frozen, Next, On, RenderElement, RenderInput, StreamingEventName, ThemeSetArgs } from 'claude-code';
import { Effect, type FileSystem, Layer, ManagedRuntime, MutableRef, Option, type Path, type PlatformError, Predicate, Record, type Ref, Struct } from 'effect';
import type { HttpClient } from 'effect/http';
import type { KeyValueStore } from 'effect/persistence';
import type { ChildProcessSpawner } from 'effect/process';
import { Engine } from '#/engine';
import { dispatch, type Hook, settle } from '#/host/dispatch';
import { makeEngine } from '#/host/engine';
import { makePlatform } from '#/host/platform';
import { makeUi } from '#/host/ui';
import type { Agent, Mod, Render, Tool } from '#/mod';
import { Ledger } from '#/session/ledger';
import { Ui } from '#/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Table<R, F> = { readonly [N in Exclude<EventName, StreamingEventName>]?: Hook<N, R, F> };
type Provided = Engine | Ledger | Ui | FileSystem.FileSystem | HttpClient.HttpClient | KeyValueStore.KeyValueStore | ChildProcessSpawner.ChildProcessSpawner | Path.Path;
interface Live<A, E, S> {
    readonly runtime: ManagedRuntime.ManagedRuntime<A | Provided, E | PlatformError.PlatformError>;
    readonly ui: ReturnType<typeof makeUi<S, A | Provided>>;
}
interface Instance<A, E, F extends Error | { readonly _tag: string }, S = never> {
    readonly layer: Layer.Layer<A, E, Provided>;
    readonly tables: readonly Table<A | Provided, F | PlatformError.PlatformError>[];
    readonly tools: Record.ReadonlyRecord<string, Tool<A | Provided, F>>;
    readonly agents: Record.ReadonlyRecord<string, Agent>;
    readonly live: MutableRef.MutableRef<Option.Option<Live<A, E, S>>>;
    readonly turns: Parameters<typeof makeEngine>[1];
    readonly observedTheme: Ref.Ref<readonly [revision: number, held: Option.Option<{ readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> }>]>;
    readonly render: Option.Option<Render<S, A | Provided, F>>;
    readonly band: Option.Option<NonNullable<Mod<A, E, F, S>['band']> & { readonly rows: Option.Option.Value<Parameters<typeof makeEngine>[2]> }>;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

function start<A, E, F extends Error | { readonly _tag: string }, S>($: EngineInterface, instance: Instance<A, E, F, S>): Live<A, E, S> {
    return Option.getOrElse(MutableRef.get(instance.live), () => {
        const ui = makeUi($, {
            ...(Option.isSome(instance.render) ? { render: instance.render.value } : {}),
            ...(Option.isSome(instance.band) ? { band: instance.band.value } : {}),
            observedTheme: instance.observedTheme,
            run: (effect) => Option.match(MutableRef.get(instance.live), { onNone: () => start($, instance).runtime, onSome: Struct.get('runtime') }).runPromise(effect),
        });
        const made = ui.follow.pipe(
            Layer.provideMerge(instance.layer),
            Layer.provideMerge(Layer.mergeAll(Layer.effect(Engine, makeEngine($, instance.turns, Option.map(instance.band, Struct.get('rows')), instance.tools, instance.agents)), Ledger.layer, Layer.succeed(Ui)(ui.service))),
            Layer.provideMerge(makePlatform($)),
            ManagedRuntime.make,
        );
        const entry: Live<A, E, S> = { runtime: made, ui };
        MutableRef.set(instance.live, Option.some(entry));
        made.runPromise(Effect.void).catch(() => {
            MutableRef.compareAndSet(instance.live, Option.some(entry), Option.none());
            return made.dispose();
        });
        return entry;
    });
}

function serve<A, E, F extends Error | { readonly _tag: string }, S, N extends Exclude<EventName, StreamingEventName>>(
    $: EngineInterface,
    instance: Instance<A, E, F, S>,
    e: Frozen<Args<N>>,
    next: ((input: Frozen<Args<N>>) => Promise<EventResult<N>>) & Pick<Next<N>, 'budget' | 'event' | 'origin' | 'signal'>,
    tables: readonly { readonly [K in N]?: Hook<K, A | Provided, F | PlatformError.PlatformError> }[] = instance.tables,
) {
    return settle(start($, instance).runtime, dispatch(tables, e, next), next.signal);
}

function drawBand<A, E, F extends Error | { readonly _tag: string }, S>($: EngineInterface, instance: Instance<A, E, F, S>, e: Frozen<RenderInput<'AbovePrompt'>>, next: ((e: Frozen<RenderInput<'AbovePrompt'>>) => Promise<RenderElement>) & Pick<Next, 'signal'>) {
    const active = MutableRef.get(instance.live);
    if (Option.isNone(active)) {
        return next(e);
    }
    return settle(active.value.runtime, active.value.ui.drawBand($.ui.resolve(e), e, next), next.signal);
}

function recover<E, R>($: EngineInterface, e: E, next: ((e: E) => R) & Caught & Pick<Next, 'event' | 'signal'>) {
    const subject = Predicate.hasProperty(e, 'tool') && Predicate.isString(e.tool) ? `${next.event}:${e.tool}` : next.event;
    if (!next.signal.aborted) {
        $.ui.log([`${subject} hook failed`, next.error.kind, next.error.message].filter(Predicate.isString).join(': '), { to: 'debug' });
    }
    return next(e);
}

function registerHooks<A, E, F extends Error | { readonly _tag: string }, S>(on: On, instance: Instance<A, E, F, S>) {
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { drawBand, type Instance, type Provided, recover, registerHooks, serve, start, type Table };
