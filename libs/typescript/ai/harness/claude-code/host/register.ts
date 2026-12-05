import type { Args, Caught, EngineInterface, EventName, EventResult, Frozen, Next, On, RenderElement, RenderInput, StreamingEventName } from 'claude-code';
import { Array, Effect, type FileSystem, Layer, ManagedRuntime, MutableRef, Option, type Path, type PlatformError, Predicate, Record, Ref, Struct } from 'effect';
import type { HttpClient } from 'effect/http';
import type { KeyValueStore } from 'effect/persistence';
import type { ChildProcessSpawner } from 'effect/process';
import { Engine, Plugin } from '#/engine';
import { dispatch, type Hook, settle } from '#/host/dispatch';
import { makeEngine, makePlugin } from '#/host/engine';
import { makePlatform } from '#/host/platform';
import { follow, lower, type Mounted, makeDraft, makePanes, makePlaced, makeTheme } from '#/host/ui';
import type { Agent, Mod, Tool } from '#/mod';
import { Ledger } from '#/session/ledger';
import { Draft, Panes, Placed, Theme } from '#/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Table<R, F> = { readonly [N in Exclude<EventName, StreamingEventName>]?: Hook<N, R, F> };
type Provided = Engine | Ledger | Draft | Panes | Placed | Plugin | Theme | FileSystem.FileSystem | HttpClient.HttpClient | KeyValueStore.KeyValueStore | ChildProcessSpawner.ChildProcessSpawner | Path.Path;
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

// --- [COMPOSITION] ---------------------------------------------------------------------

function start<A, E, F, S>($: EngineInterface, instance: Instance<A, E, F, S>) {
    return Option.getOrElse(MutableRef.get(instance.live), () => {
        const made = follow($, instance.render).pipe(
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
            Layer.provideMerge(makePlatform($)),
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { drawBand, type Instance, type Provided, recover, registerHooks, serve, start, type Table };
