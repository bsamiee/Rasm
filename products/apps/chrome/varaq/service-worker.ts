import { Color } from '@rasm/color/color';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionEvents } from '@rasm/web-extension/events';
import { Scripting } from '@rasm/web-extension/scripting';
import { Storage } from '@rasm/web-extension/storage';
import { Array, Clock, Data, Duration, Effect, FiberHandle, Function, MutableRef, Number, Option, Record, Result, Schema, Semaphore, Stream, SynchronizedRef, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Capture } from '#/capture';
import { Defaults } from '#/defaults';
import type manifest from '#/manifest.json';
import { Message } from '#/message';
import { path } from '#/overlay/host?script';
import { release } from '#/overlay/release?injection';
import { Tabs } from '#/tabs';
import surfaceCss from '#/overlay/surface.css?inline';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;
const PORT_MODES: Record.ReadonlyRecord<string, typeof Message.Mode.Type> = { [Defaults.ports.switcher]: 'overlay', [Defaults.ports.popup]: 'popup' };
const POPUP_PATH = 'popup.html';
const BACKDROPS = [Color.of(Color.gamuts.sRGB.space, [0, 0, 0]), Color.of(Color.gamuts.sRGB.space, [1, 1, 1])] as const;
const SyncChanges = Schema.Record(Schema.String, Schema.Unknown);
const decodeSubframeRelease = Schema.decodeUnknownOption(Message.SubframeRelease);
const UNBOUNDED = { concurrency: 'unbounded', discard: true } as const;
const elapsedMillis = Clock.monotonicTimeNanos.pipe(Effect.map((at) => Duration.toMillis(Duration.nanos(at))));

// --- [MODELS] --------------------------------------------------------------------------

class Session extends Data.Class<{
    readonly key: string;
    readonly hostTabId: number;
    readonly hostWindowId: number;
    readonly by: number;
    readonly lastTapAt: number;
    readonly phase: Data.TaggedEnum<{ Arming: { readonly deadline: number }; Holding: object; Latched: object }>;
    readonly host: Option.Option<{ readonly send: (message: typeof Message.HostIn.Type) => Effect.Effect<void>; readonly close: Effect.Effect<void> }>;
    readonly view: Option.Option<{ readonly send: (message: typeof Message.ViewIn.Type) => Effect.Effect<void>; readonly close: Effect.Effect<void>; readonly port: chrome.runtime.Port }>;
}> {
    with(p: Partial<Pick<Session, 'by' | 'lastTapAt' | 'phase' | 'host' | 'view'>>): Session {
        return new Session({ ...this, ...p });
    }
}

const Phase = Data.taggedEnum<Session['phase']>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const sendChannel = <A>(channel: Option.Option<{ readonly send: (message: A) => Effect.Effect<void> }>, payload: A): Effect.Effect<void> => Option.match(channel, { onNone: () => Effect.void, onSome: ({ send }) => send(payload) });
const closeChannel = <A>(channel: Option.Option<{ readonly send: (message: A) => Effect.Effect<void>; readonly close: Effect.Effect<void> }>, farewell: A): Effect.Effect<void> => Option.match(channel, { onNone: () => Effect.void, onSome: ({ send, close }) => send(farewell).pipe(Effect.andThen(close)) });
const tabIdOrNone = (tab: Option.Option<chrome.tabs.Tab>): number => Option.match(tab, { onNone: () => browser.tabs.TAB_ID_NONE, onSome: ({ id }) => id ?? browser.tabs.TAB_ID_NONE });
const pair = (light: Color, dark: Color): string => `light-dark(${light.toCss()}, ${dark.toCss()})`;

const closeSession = (s: Session): Effect.Effect<void> =>
    Effect.all([closeChannel(s.host, Message.HostIn.cases.Close.make({ key: s.key })), closeChannel(s.view, Message.ViewIn.cases.Close.make({})), Effect.ignoreCause(ExtensionError.call('close subframe release', () => browser.tabs.sendMessage(s.hostTabId, { _tag: 'Close', key: s.key })))], UNBOUNDED);

const openMissingShortcuts = ExtensionError.call('extension commands', () => browser.commands.getAll(), { _tag: 'Unreadable' }).pipe(
    Effect.flatMap((cmds) => (cmds.some(({ name = '', shortcut }) => shortcut === '' && Record.has<string, number>(DIRECTIONS, name)) ? ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' })) : Effect.void)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const scope = yield* Effect.scope;
    const injectRelease = (tabId: number, key: string) => Scripting.inject({ tabId, allFrames: true }, { kind: 'injection', func: release, args: [key] }).pipe(Effect.ignoreCause, Effect.forkIn(scope), Effect.asVoid);
    const fork = Effect.runForkWith(yield* Effect.context<never>());
    const active = yield* SynchronizedRef.make(Option.none<Session>());
    const materialRef = yield* SynchronizedRef.make(Option.none<string>());
    const fileAllowedRef = MutableRef.make(false);
    const capture = yield* Capture.make((url) => Tabs.isInjectableUrl(url, MutableRef.get(fileAllowedRef)));

    const modifySession = <E = never>(pred: (s: Session) => boolean, upd: (s: Session) => readonly [Effect.Effect<void, E>, Option.Option<Session>]): Effect.Effect<void, E> =>
        active.pipe(
            SynchronizedRef.modify((cur) => cur.pipe(Option.filter(pred), Option.match({ onNone: (): readonly [Effect.Effect<void, E>, Option.Option<Session>] => [Effect.void, cur], onSome: upd }))),
            Effect.flatten,
        );
    const dropSession = <E = never>(pred: (s: Session) => boolean, after: Effect.Effect<void, E> = Effect.void): Effect.Effect<void, NoInfer<E>> => modifySession(pred, (s) => [closeSession(s).pipe(Effect.andThen(after)), Option.none()]);
    const attachToKey = (key: string, onMatch: (s: Session) => Effect.Effect<Session>): Effect.Effect<boolean> =>
        SynchronizedRef.modifyEffect(active, (state) =>
            state.pipe(
                Option.filter((s) => s.key === key),
                Option.match({ onNone: () => Effect.succeed([false, state] as const), onSome: (s) => onMatch(s).pipe(Effect.map((next) => [true, Option.some(next)] as const)) }),
            ),
        );
    const sendVar = (name: '--page-zoom' | '--panel-block', value: string, owns: (session: Session) => boolean) =>
        active.pipe(
            SynchronizedRef.get,
            Effect.flatMap((cur) => cur.pipe(Option.filter(owns), Option.match({ onNone: () => Effect.void, onSome: ({ host }) => sendChannel(host, Message.HostIn.cases.Var.make({ name, value })) }))),
        );

    const computeMaterial = Storage.getMany('sync', Defaults.colors, Defaults.Colors).pipe(
        Effect.orElseSucceed(() => Defaults.colors),
        Effect.map(({ seed, accent }) => {
            const scheme = ColorScheme.derive({ seeds: { accent: seed }, variant: { _tag: 'Tonal', accent } }).pipe(
                Result.orElse(() => ColorScheme.derive({ seeds: { accent: Defaults.colors.seed }, variant: { _tag: 'Tonal', accent: Defaults.colors.accent } })),
                Result.getOrElse(() => ColorScheme.default),
            );
            return Result.match(Result.all({ glass: Material.glass({ scheme, backdrops: BACKDROPS }), scrim: Material.scrim({ scheme, backdrops: BACKDROPS, mode: 'dark' }) }), {
                onFailure: () => `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; } }`,
                onSuccess: ({ glass: { light, dark }, scrim }) =>
                    `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; --glass-start: ${pair(light.start, dark.start)}; --glass-end: ${pair(light.end, dark.end)}; --glass-opaque: ${pair(light.opaque, dark.opaque)}; --hairline: ${pair(light.hairline, dark.hairline)}; --specular-top: ${pair(light.specular, dark.specular)}; --ink: ${pair(light.ink, dark.ink)}; --ink-muted: ${pair(light.inkMuted, dark.inkMuted)}; --ring: ${pair(light.ring, dark.ring)}; --accent-soft: ${pair(scheme.light.selected, scheme.dark.selected)}; --card-fill: ${pair(scheme.light.surface, scheme.dark.surface)}; --tint: ${pair(scheme.light.hover, scheme.dark.hover)}; --scrim-bg: ${scrim.fill.toCss()}; --scrim-opaque: ${scrim.opaque.toCss()}; --scrim-ink: ${scrim.ink.toCss()}; --scrim-ink-muted: ${scrim.inkMuted.toCss()}; --shadow-key: ${pair(scheme.light.shadowKey, scheme.dark.shadowKey)}; --shadow-ambient: ${pair(scheme.light.shadowAmbient, scheme.dark.shadowAmbient)}; } }`,
            });
        }),
        Effect.tap((css) => Effect.ignoreCause(Storage.set('session', { [Defaults.storage.material]: css }))),
    );
    const readMaterial: Effect.Effect<string> = SynchronizedRef.modifyEffect(
        materialRef,
        Option.match({
            onSome: (css) => Effect.succeed([css, Option.some(css)] as const),
            onNone: () =>
                Storage.get('session', Defaults.storage.material, Schema.String).pipe(
                    Effect.orElseSucceed(Option.none<string>),
                    Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => computeMaterial })),
                    Effect.map((css) => [css, Option.some(css)] as const),
                ),
        }),
    );
    const syncMaterial = Effect.gen(function* () {
        const css = yield* computeMaterial;
        yield* SynchronizedRef.set(materialRef, Option.some(css));
        yield* Option.match(yield* SynchronizedRef.get(active), { onNone: () => Effect.void, onSome: ({ host, view }) => Effect.all([sendChannel(host, Message.HostIn.cases.Theme.make({ css: `${surfaceCss}\n${css}` })), sendChannel(view, Message.ViewIn.cases.Theme.make({ css }))], UNBOUNDED) });
    });
    const updatePopup = (tabId: number, url: string | undefined) => Effect.ignoreCause(ExtensionError.call('set action popup', () => browser.action.setPopup({ tabId, popup: Tabs.isInjectableUrl(url, MutableRef.get(fileAllowedRef)) ? '' : POPUP_PATH })));
    const syncAllPopups = Effect.gen(function* () {
        MutableRef.set(fileAllowedRef, yield* ExtensionError.call('file scheme access', () => browser.extension.isAllowedFileSchemeAccess(), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Function.constFalse)));
        const tabs = yield* ExtensionError.call('query tabs for popup sync', () => browser.tabs.query({}), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Array.empty<chrome.tabs.Tab>));
        yield* Effect.forEach(tabs, (tab) => UndefinedOr.match(tab.id, { onUndefined: () => Effect.void, onDefined: (id) => updatePopup(id, tab.url) }), UNBOUNDED);
    });
    const stepDirect = (hostTabId: number, by: number) => Tabs.snapshot(hostTabId).pipe(Effect.flatMap(({ tabs }) => Option.match(Tabs.stepTarget(tabs, hostTabId, by), { onNone: () => Effect.void, onSome: ({ id, windowId }) => Tabs.activate(id, windowId) })));
    const stepAndClose = (s: Session) => [closeSession(s).pipe(Effect.andThen(stepDirect(s.hostTabId, s.by))), Option.none()] as const;
    const handleRelease = (key: string) =>
        modifySession(
            (s) => s.key === key && !Phase.$is('Latched')(s.phase),
            (s) => Phase.$match(s.phase, { Arming: () => stepAndClose(s), Holding: () => Option.match(s.view, { onNone: () => stepAndClose(s), onSome: ({ send }) => [send(Message.ViewIn.cases.Released.make({})), Option.some(s)] as const }), Latched: () => [Effect.void, Option.some(s)] as const }),
        );
    const arrive = (windowId: number) => Effect.all([capture.survey({ windowId }), Tabs.current.pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: ({ id }) => UndefinedOr.match(id, { onUndefined: () => Effect.void, onDefined: Tabs.recordVisit }) })))], UNBOUNDED);

    const invokeOverlay = Effect.fnUntraced(function* (tab: chrome.tabs.Tab, by: number, held: boolean) {
        yield* capture.schedule(tab);
        const hostTabId = tab.id ?? browser.tabs.TAB_ID_NONE;
        const materialCss = yield* readMaterial;
        const { key, previous } = yield* SynchronizedRef.modifyEffect(
            active,
            Effect.fnUntraced(function* (current) {
                const now = yield* elapsedMillis;
                return yield* current.pipe(
                    Option.filter((s) => s.hostTabId === hostTabId),
                    Option.match({
                        onSome: Effect.fnUntraced(function* (s) {
                            const coalesced = now - s.lastTapAt <= Defaults.coalesceMs;
                            const nextPhase = Phase.$match(s.phase, { Arming: () => s.phase, Holding: () => s.phase, Latched: () => (held ? Phase.Holding() : s.phase) });
                            const nextBy = coalesced || Option.isNone(s.view) || Phase.$is('Arming')(s.phase) ? s.by + by : s.by;
                            yield* Effect.all([sendChannel(s.view, Message.ViewIn.cases.Step.make({ by })), held && Phase.$is('Latched')(s.phase) ? injectRelease(hostTabId, s.key) : Effect.void], UNBOUNDED);
                            return [Option.none<{ readonly key: string; readonly previous: Option.Option<Session> }>(), Option.some(s.with({ by: nextBy, lastTapAt: now, phase: nextPhase }))] as const;
                        }),
                        onNone: () => {
                            const minted = SecureRandom.uuidV7Unsafe();
                            const phase = held ? Phase.Arming({ deadline: now + Defaults.armDelayMs }) : Phase.Latched();
                            return Effect.succeed([Option.some({ key: minted, previous: current }), Option.some(new Session({ key: minted, hostTabId, hostWindowId: tab.windowId, by, lastTapAt: now, phase, host: Option.none(), view: Option.none() }))] as const);
                        },
                    }),
                );
            }),
        ).pipe(Effect.flatMap(Effect.fromOption));
        yield* Option.match(previous, { onNone: () => Effect.void, onSome: closeSession });
        const { zoom } = yield* Scripting.inject({ tabId: hostTabId, frameIds: [0] }, { kind: 'script', file: path }).pipe(
            Effect.tapError(() => Effect.all([Effect.ignoreCause(ExtensionError.call('restore popup fallback', () => browser.action.setPopup({ tabId: hostTabId, popup: POPUP_PATH }))), dropSession((s) => s.key === key), stepDirect(hostTabId, by)], UNBOUNDED)),
            Effect.option,
            Effect.flatMap(Effect.fromOption),
        );
        yield* held ? injectRelease(hostTabId, key) : Effect.void;
        yield* Effect.gen(function* () {
            const rawPort = yield* Effect.try({ try: () => browser.tabs.connect(hostTabId, { name: Defaults.ports.host, frameId: 0 }), catch: ExtensionError.from({ _tag: 'Unavailable' }, Defaults.ports.host) });
            const host = yield* Scripting.port(rawPort, Message.HostOut, { outgoing: Message.HostIn });
            const channel = { send: (p: typeof Message.HostIn.Type) => Effect.ignoreCause(host.send(p)), close: Effect.sync(() => rawPort.disconnect()).pipe(Effect.ignoreCause) };
            const style = `--page-zoom:${zoom};--panel-block:${Defaults.panelBlock}px`;
            yield* host.messages.pipe(
                Stream.runForEach(Message.HostOut.match({ Mounted: () => Effect.void, Blurred: (m) => modifySession((i) => i.key === m.key, stepAndClose), Released: (m) => handleRelease(m.key), Dismissed: (m) => dropSession((s) => s.key === m.key) })),
                Effect.ignoreCause,
                Effect.when(
                    attachToKey(key, (i) =>
                        channel.send(Message.HostIn.cases.Open.make({ key, src: browser.runtime.getURL(`switcher/page.html#${key}`), title: browser.i18n.getMessage('switcher'), style, css: `${surfaceCss}\n${materialCss}`, reveal: !Phase.$is('Arming')(i.phase) })).pipe(Effect.as(i.with({ host: Option.some(channel) }))),
                    ),
                ),
            );
        }).pipe(Effect.scoped, Effect.ensuring(dropSession((s) => s.key === key)), Effect.forkIn(scope));
    }, Effect.catchNoSuchElement);

    yield* Tabs.trackReplacements;
    yield* Storage.changes('sync', SyncChanges).pipe(
        Stream.runForEach(() => syncMaterial),
        Effect.ignoreCause({ log: 'Warn' }),
        Effect.forkScoped,
    );
    yield* ExtensionEvents.handle(browser.tabs.onZoomChange, ({ tabId, newZoomFactor }) => sendVar('--page-zoom', `${newZoomFactor}`, (s) => s.hostTabId === tabId));
    yield* ExtensionEvents.listen(browser.commands.onCommand, (command, tab) => {
        fork(
            Record.get<string, number>(DIRECTIONS, command).pipe(
                Option.map((direction) =>
                    tab?.id !== undefined && Tabs.isInjectableUrl(tab.url, MutableRef.get(fileAllowedRef))
                        ? invokeOverlay(tab, direction, true)
                        : Effect.tryPromise({ try: () => browser.action.openPopup(tab === undefined ? undefined : { windowId: tab.windowId }), catch: Function.constVoid }).pipe(Effect.catch(() => stepDirect(tab?.id ?? browser.tabs.TAB_ID_NONE, direction))),
                ),
                Effect.transposeOption,
                Effect.ignoreCause({ log: 'Warn' }),
            ),
        );
    });
    yield* ExtensionEvents.handle(browser.action.onClicked, (tab) => invokeOverlay(tab, DIRECTIONS['cycle-forward'], false));
    yield* ExtensionEvents.handle(browser.runtime.onConnect, (rawPort) =>
        Option.match(Record.get(PORT_MODES, rawPort.name), {
            onNone: () => Effect.void,
            onSome: Effect.fnUntraced(function* (mode: typeof Message.Mode.Type) {
                const [thumbs, live, pushes] = yield* Effect.all([FiberHandle.make<void, never>(), FiberHandle.make<void, never>(), Semaphore.make(1)]);
                const view = yield* Scripting.port(rawPort, Message.ViewOut, { outgoing: Message.ViewIn });
                const send = (p: typeof Message.ViewIn.Type): Effect.Effect<void> => Effect.ignoreCause(view.send(p));
                const closePort = Effect.sync(() => rawPort.disconnect()).pipe(Effect.ignoreCause);
                const close = Effect.all([FiberHandle.clear(thumbs), FiberHandle.clear(live)], UNBOUNDED).pipe(Effect.andThen(closePort));
                const owns = (s: Session) => Option.exists(s.view, ({ port }) => port === rawPort);
                const streamThumbs = (urls: readonly string[]) => capture.stream(urls, (url, blob) => send(Message.ViewIn.cases.Thumb.make({ url, blob }))).pipe(Effect.ignoreCause);
                const sendSnapshot = (hostTabId: number) => pushes.withPermit(Tabs.snapshot(hostTabId).pipe(Effect.flatMap((snapshot) => send(Message.ViewIn.cases.Updated.make(snapshot)))));
                const follow = (hostTabId: number) => FiberHandle.run(live, Tabs.changes.pipe(Stream.runForEach(() => Effect.ignoreCause(sendSnapshot(hostTabId)))));
                const closeActive = <E = never>(after: Effect.Effect<void, E> = Effect.void) => (mode === 'popup' ? close.pipe(Effect.andThen(after)) : dropSession(owns, after));
                const onView = Message.ViewOut.match({
                    Ready:
                        mode === 'popup'
                            ? Effect.fnUntraced(function* () {
                                  const [css, activeTab] = yield* Effect.all([readMaterial, Tabs.current], { concurrency: 'unbounded' });
                                  const hostTabId = tabIdOrNone(activeTab);
                                  const { tabs, closed } = yield* Tabs.snapshot(hostTabId);
                                  yield* send(Message.ViewIn.cases.Init.make({ hostTabId, hostWindowId: Option.match(activeTab, { onNone: () => browser.windows.WINDOW_ID_NONE, onSome: ({ windowId }) => windowId }), by: 0, phase: 'Latched', css, tabs, closed }));
                                  yield* Effect.all([FiberHandle.run(thumbs, streamThumbs(tabs.map(({ url }) => url))), follow(hostTabId)], UNBOUNDED);
                              })
                            : Effect.fnUntraced(function* ({ key }) {
                                  const [css, current] = yield* Effect.all([readMaterial, SynchronizedRef.get(active)], { concurrency: 'unbounded' });
                                  const { hostTabId } = yield* current.pipe(
                                      Option.filter((s) => s.key === key),
                                      Effect.fromOption,
                                      Effect.tapError(() => send(Message.ViewIn.cases.Close.make({})).pipe(Effect.andThen(closePort))),
                                  );
                                  const { tabs, closed } = yield* Tabs.snapshot(hostTabId);
                                  yield* attachToKey(key, (i) =>
                                      closeChannel(
                                          Option.filter(i.view, ({ port }) => port !== rawPort),
                                          Message.ViewIn.cases.Close.make({}),
                                      ).pipe(
                                          Effect.andThen(send(Message.ViewIn.cases.Init.make({ hostTabId: i.hostTabId, hostWindowId: i.hostWindowId, by: i.by, phase: i.phase._tag, css, tabs, closed }))),
                                          Effect.andThen(Effect.all([FiberHandle.run(thumbs, streamThumbs(tabs.map(({ url }) => url))), follow(i.hostTabId)], UNBOUNDED)),
                                          Effect.as(i.with({ view: Option.some({ send, close, port: rawPort }) })),
                                      ),
                                  ).pipe(Effect.filterOrElse(Function.identity, () => closePort));
                              }, Effect.catchNoSuchElement),
                    Painted: Effect.fnUntraced(function* () {
                        const current = yield* SynchronizedRef.get(active);
                        yield* current.pipe(
                            Option.filter(owns),
                            Option.map(({ phase }) => phase),
                            Option.filter(Phase.$is('Arming')),
                            Option.map(({ deadline }) =>
                                elapsedMillis.pipe(
                                    Effect.flatMap((now) => Effect.sleep(Duration.millis(Number.max(0, deadline - now)))),
                                    Effect.andThen(
                                        modifySession(
                                            (s) => owns(s) && Phase.$is('Arming')(s.phase),
                                            (s) => [sendChannel(s.host, Message.HostIn.cases.Reveal.make({ key: s.key })).pipe(Effect.andThen(send(Message.ViewIn.cases.Reveal.make({})))), Option.some(s.with({ phase: Phase.Holding() }))],
                                        ),
                                    ),
                                    Effect.forkScoped,
                                ),
                            ),
                            Effect.transposeOption,
                        );
                    }),
                    Resize: ({ panelBlock }) => sendVar('--panel-block', `${panelBlock}px`, owns),
                    Latched: () => modifySession(owns, (s) => [Phase.$is('Arming')(s.phase) ? sendChannel(s.host, Message.HostIn.cases.Reveal.make({ key: s.key })) : Effect.void, Option.some(s.with({ phase: Phase.Latched() }))]),
                    Unlatched: () =>
                        modifySession(
                            (s) => owns(s) && Phase.$is('Latched')(s.phase),
                            (s) => [injectRelease(s.hostTabId, s.key), Option.some(s.with({ phase: Phase.Holding() }))],
                        ),
                    Commit: ({ target }) => closeActive(Message.Target.match(target, { Tab: ({ tabId, windowId }) => Tabs.activate(tabId, windowId), Closed: ({ sessionId }) => Tabs.restoreClosed(sessionId) })),
                    Cancel: () => closeActive(),
                    Action: (action) => {
                        const perform = (hostTabId: number) => Tabs.perform(action, hostTabId).pipe(Effect.andThen(sendSnapshot(hostTabId)));
                        return mode === 'popup'
                            ? SynchronizedRef.get(active).pipe(Effect.flatMap(Option.match({ onSome: ({ hostTabId }) => perform(hostTabId), onNone: () => Tabs.current.pipe(Effect.map(tabIdOrNone), Effect.flatMap(perform)) })))
                            : modifySession(owns, (session) => [perform(session.hostTabId), Option.some(session)]);
                    },
                });
                yield* view.messages.pipe(Stream.runForEach(onView), Effect.ensuring(mode === 'popup' ? Effect.void : dropSession(owns)));
            }, Effect.scoped),
        }),
    );
    yield* ExtensionEvents.handle(browser.runtime.onMessage, (m: unknown, { frameId }) => Option.match(frameId === 0 ? Option.none() : decodeSubframeRelease(m), { onNone: () => Effect.void, onSome: ({ key }) => handleRelease(key) }));
    yield* ExtensionEvents.handle(browser.tabs.onActivated, ({ windowId }) => arrive(windowId));
    yield* ExtensionEvents.handle(browser.windows.onFocusChanged, (id) => (id === browser.windows.WINDOW_ID_NONE ? Effect.void : arrive(id)), { windowTypes: ['normal'] });
    yield* ExtensionEvents.handle(browser.tabs.onUpdated, (id, info, tab) => Effect.all([info.url === undefined ? Effect.void : updatePopup(id, info.url), tab.active && (info.status ?? info.url) !== undefined ? capture.schedule(tab) : Effect.void], UNBOUNDED));
    yield* ExtensionEvents.handle(browser.tabs.onCreated, (tab) => UndefinedOr.match(tab.id, { onUndefined: () => Effect.void, onDefined: (id) => updatePopup(id, tab.url) }));
    yield* ExtensionEvents.handle(browser.tabs.onRemoved, Tabs.removeVisit);
    yield* ExtensionEvents.handle(browser.tabs.onReplaced, Tabs.replaceVisit);
    yield* ExtensionEvents.handle(browser.runtime.onStartup, () => Effect.all([readMaterial, syncAllPopups], UNBOUNDED));
    yield* ExtensionEvents.handle(browser.runtime.onExtensionLoaded, ({ reason }) => Effect.all([syncMaterial, syncAllPopups, capture.survey({ windowType: 'normal' }), reason === 'install' ? openMissingShortcuts : Effect.void], UNBOUNDED));
    yield* syncAllPopups;
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
