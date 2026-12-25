import { Color } from '@rasm/color/color';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionEvents } from '@rasm/web-extension/events';
import { Scripting } from '@rasm/web-extension/scripting';
import { Storage } from '@rasm/web-extension/storage';
import { Array, Effect, FiberHandle, Function, MutableRef, Option, Record, Result, Schema, Semaphore, Stream, Struct, SynchronizedRef, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Capture } from '#/capture';
import { Defaults } from '#/defaults';
import manifest from '#/manifest.json' with { type: 'json' };
import { Message } from '#/message';
import { path } from '#/overlay/host?script';
import { release } from '#/overlay/release?injection';
import { Rank } from '#/rank';
import { Tabs } from '#/tabs';
import surfaceCss from '#/overlay/surface.css?inline';

// --- [VALUES] --------------------------------------------------------------------------

const DIRECTIONS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;
const PORT_MODES: Record.ReadonlyRecord<string, typeof Message.Mode.Type> = Record.mapEntries(Defaults.ports, (port, mode) => [port, mode]);
const BACKDROPS = [Color.of(Color.gamuts.sRGB.space, [0, 0, 0]), Color.of(Color.gamuts.sRGB.space, [1, 1, 1])] as const;
const UNBOUNDED = { concurrency: 'unbounded', discard: true } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Channel<A> = { readonly send: (message: A) => Effect.Effect<void>; readonly close: Effect.Effect<void> };

type Session = {
    readonly key: string;
    readonly hostTabId: number;
    readonly hostWindowId: number;
    readonly by: number;
    readonly phase: typeof Message.Phase.Type;
    readonly host: Option.Option<Channel<typeof Message.HostIn.Type>>;
    readonly view: Option.Option<Channel<typeof Message.ViewIn.Type> & { readonly port: chrome.runtime.Port }>;
};

const SyncChanges = Schema.Record(Schema.String, Schema.Unknown);
const decodeSubframeRelease = Schema.decodeUnknownOption(Message.SubframeRelease);

// --- [OPERATIONS] ----------------------------------------------------------------------

const sendChannel = <A>(channel: Option.Option<Channel<A>>, payload: A): Effect.Effect<void> => Option.match(channel, { onNone: () => Effect.void, onSome: ({ send }) => send(payload) });
const closeChannel = <A>(channel: Option.Option<Channel<A>>, farewell: A): Effect.Effect<void> => Option.match(channel, { onNone: () => Effect.void, onSome: ({ send, close }) => send(farewell).pipe(Effect.andThen(close)) });
const tabIdOrNone = (tab: Option.Option<chrome.tabs.Tab>): number => Option.getOrUndefined(tab)?.id ?? browser.tabs.TAB_ID_NONE;
const pair = (light: Color, dark: Color): string => `light-dark(${light.toCss()}, ${dark.toCss()})`;

const closeSession = ({ key, host, view, hostTabId }: Session): Effect.Effect<void> => {
    const close = Message.HostIn.cases.Close.make({ key });
    return Effect.all([closeChannel(host, close), closeChannel(view, Message.ViewIn.cases.Close.make({})), Effect.ignoreCause(ExtensionError.call('close subframe release', () => browser.tabs.sendMessage(hostTabId, close)))], UNBOUNDED);
};

const openMissingShortcuts = ExtensionError.call('extension commands', () => browser.commands.getAll(), { _tag: 'Unreadable' }).pipe(
    Effect.flatMap((cmds) => (cmds.some(({ name = '', shortcut }) => shortcut === '' && Record.has<string, number>(DIRECTIONS, name)) ? ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' })) : Effect.void)),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    const sendVar = (name: (typeof Message.HostIn.cases.Var.Type)['name'], value: string, owns: (session: Session) => boolean) =>
        active.pipe(
            SynchronizedRef.get,
            Effect.flatMap((cur) => cur.pipe(Option.filter(owns), Option.match({ onNone: () => Effect.void, onSome: ({ host }) => sendChannel(host, Message.HostIn.cases.Var.make({ name, value })) }))),
        );

    const computeMaterial = Storage.getMany('sync', Defaults.colors, Defaults.Colors).pipe(
        Effect.orElseSucceed(() => Defaults.colors),
        Effect.map(({ seed, accent }) => {
            const scheme = ColorScheme.derive({ tones: { accent }, variant: { _tag: 'Tonal', source: seed } }).pipe(
                Result.orElse(() => ColorScheme.derive({ tones: { accent: Defaults.colors.accent }, variant: { _tag: 'Tonal', source: Defaults.colors.seed } })),
                Result.getOrElse(() => ColorScheme.default),
            );
            return Result.match(Result.all({ glass: Material.glass({ scheme, backdrops: BACKDROPS }), scrim: Material.scrim({ scheme, backdrops: BACKDROPS, mode: 'dark' }) }), {
                onFailure: () => `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; } }`,
                onSuccess: ({ glass: { light, dark }, scrim }) => {
                    const { 'accent-tint-pressed': selected, surface, 'neutral-tint': tint, 'shadow-key': key, 'shadow-ambient': ambient } = scheme.colors;
                    return `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; --glass-start: ${pair(light.start, dark.start)}; --glass-end: ${pair(light.end, dark.end)}; --glass-opaque: ${pair(light.opaque, dark.opaque)}; --hairline: ${pair(light.hairline, dark.hairline)}; --specular-top: ${pair(light.specular, dark.specular)}; --ink: ${pair(light.ink, dark.ink)}; --ink-muted: ${pair(light.inkMuted, dark.inkMuted)}; --ring: ${pair(light.ring, dark.ring)}; --accent-soft: ${pair(selected.light, selected.dark)}; --card-fill: ${pair(surface.light, surface.dark)}; --tint: ${pair(tint.light, tint.dark)}; --scrim-bg: ${scrim.fill.toCss()}; --scrim-opaque: ${scrim.opaque.toCss()}; --scrim-ink: ${scrim.ink.toCss()}; --scrim-ink-muted: ${scrim.inkMuted.toCss()}; --shadow-key: ${pair(key.light, key.dark)}; --shadow-ambient: ${pair(ambient.light, ambient.dark)}; } }`;
                },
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
    const updatePopup = (tabId: number, url?: string) => Effect.ignoreCause(ExtensionError.call('set action popup', () => browser.action.setPopup({ tabId, popup: Tabs.isInjectableUrl(url, MutableRef.get(fileAllowedRef)) ? '' : manifest.action.default_popup })));
    const syncAllPopups = Effect.gen(function* () {
        MutableRef.set(fileAllowedRef, yield* ExtensionError.call('file scheme access', () => browser.extension.isAllowedFileSchemeAccess(), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Function.constFalse)));
        const tabs = yield* ExtensionError.call('query tabs for popup sync', () => browser.tabs.query({}), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Array.empty<chrome.tabs.Tab>));
        yield* Effect.forEach(tabs, (tab) => UndefinedOr.match(tab.id, { onUndefined: () => Effect.void, onDefined: (id) => updatePopup(id, tab.url) }), UNBOUNDED);
    });
    const stepDirect = (hostTabId: number, by: number) => Tabs.snapshot(hostTabId).pipe(Effect.flatMap(({ tabs }) => Option.match(Rank.step(tabs, hostTabId, by), { onNone: () => Effect.void, onSome: ({ id, windowId }) => Tabs.activate(id, windowId) })));
    const stepAndClose = (s: Session) => [closeSession(s).pipe(Effect.andThen(stepDirect(s.hostTabId, s.by))), Option.none()] as const;
    const handleRelease = (key: string) =>
        modifySession(
            (s) => s.key === key && s.phase !== 'Latched',
            (s) => (s.phase === 'Arming' ? stepAndClose(s) : Option.match(s.view, { onNone: () => stepAndClose(s), onSome: ({ send }) => [send(Message.ViewIn.cases.Released.make({})), Option.some(s)] as const })),
        );

    const invokeOverlay = Effect.fnUntraced(function* (tab: chrome.tabs.Tab, by: number, held: boolean) {
        yield* capture.schedule(tab);
        const hostTabId = tab.id ?? browser.tabs.TAB_ID_NONE;
        const materialCss = yield* readMaterial;
        const { key, previous } = yield* SynchronizedRef.modifyEffect(active, (current) =>
            current.pipe(
                Option.filter((s) => s.hostTabId === hostTabId),
                Option.match({
                    onSome: Effect.fnUntraced(function* (s) {
                        const unlatched = held && s.phase === 'Latched';
                        yield* Effect.all([sendChannel(s.view, Message.ViewIn.cases.Step.make({ by })), unlatched ? injectRelease(hostTabId, s.key) : Effect.void], UNBOUNDED);
                        return [Option.none<{ readonly key: string; readonly previous: Option.Option<Session> }>(), Option.some<Session>({ ...s, by: s.by + by, phase: unlatched ? 'Holding' : s.phase })] as const;
                    }),
                    onNone: () => {
                        const minted = SecureRandom.uuidV7Unsafe();
                        return Effect.succeed([Option.some({ key: minted, previous: current }), Option.some<Session>({ key: minted, hostTabId, hostWindowId: tab.windowId, by, phase: held ? 'Arming' : 'Latched', host: Option.none(), view: Option.none() })] as const);
                    },
                }),
            ),
        ).pipe(Effect.flatMap(Effect.fromOption));
        yield* Option.match(previous, { onNone: () => Effect.void, onSome: closeSession });
        const { zoom } = yield* Scripting.inject({ tabId: hostTabId, frameIds: [0] }, { kind: 'script', file: path }).pipe(
            Effect.tapError(() => Effect.all([updatePopup(hostTabId), dropSession((s) => s.key === key), stepDirect(hostTabId, by)], UNBOUNDED)),
            Effect.option,
            Effect.flatMap(Effect.fromOption),
        );
        yield* held ? injectRelease(hostTabId, key) : Effect.void;
        yield* Effect.gen(function* () {
            const rawPort = yield* Effect.try({ try: () => browser.tabs.connect(hostTabId, { name: Defaults.hostPort, frameId: 0 }), catch: ExtensionError.from({ _tag: 'Unavailable' }, Defaults.hostPort) });
            const host = yield* Scripting.port(rawPort, Message.HostOut, { outgoing: Message.HostIn });
            const channel = { send: (p: typeof Message.HostIn.Type) => Effect.ignoreCause(host.send(p)), close: Effect.sync(() => rawPort.disconnect()).pipe(Effect.ignoreCause) };
            const style = `--page-zoom:${zoom};--panel-block:${Defaults.panelBlock}px`;
            yield* host.messages.pipe(
                Stream.runForEach(Message.HostOut.match({ Mounted: () => Effect.void, Blurred: (m) => modifySession((i) => i.key === m.key, stepAndClose), Released: (m) => handleRelease(m.key), Dismissed: (m) => dropSession((s) => s.key === m.key) })),
                Effect.ignoreCause,
                Effect.when(
                    attachToKey(key, (i) =>
                        channel.send(Message.HostIn.cases.Open.make({ key, src: browser.runtime.getURL(`switcher/page.html#${key}`), title: browser.i18n.getMessage('switcher'), style, css: `${surfaceCss}\n${materialCss}`, reveal: i.phase !== 'Arming' })).pipe(Effect.as({ ...i, host: Option.some(channel) })),
                    ),
                ),
            );
        }).pipe(Effect.scoped, Effect.ensuring(dropSession((s) => s.key === key)), Effect.forkIn(scope));
    }, Effect.catchNoSuchElement);

    yield* Tabs.track;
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
                const sendSnapshot = (hostTabId: number) => pushes.withPermit(Tabs.snapshot(hostTabId).pipe(Effect.flatMap((snapshot) => send(Message.ViewIn.cases.Updated.make(snapshot)))));
                const closeActive = <E = never>(after: Effect.Effect<void, E> = Effect.void) => (mode === 'popup' ? close.pipe(Effect.andThen(after)) : dropSession(owns, after));
                const initialize = Effect.fnUntraced(function* (init: typeof Message.ViewIn.cases.Init.Type) {
                    yield* send(init);
                    const previews = capture.stream(init.tabs.map(Struct.get('url')), (url, blob) => send(Message.ViewIn.cases.Thumb.make({ url, blob })));
                    const updates = Tabs.changes.pipe(Stream.runForEach(() => Effect.ignoreCause(sendSnapshot(init.hostTabId))));
                    yield* Effect.all([previews.pipe(Effect.ignoreCause, FiberHandle.run(thumbs)), FiberHandle.run(live, updates)], UNBOUNDED);
                });
                const onView = Message.ViewOut.match({
                    Ready:
                        mode === 'popup'
                            ? Effect.fnUntraced(function* () {
                                  const [css, activeTab] = yield* Effect.all([readMaterial, Tabs.current], { concurrency: 'unbounded' });
                                  const hostTabId = tabIdOrNone(activeTab);
                                  const { tabs, closed } = yield* Tabs.snapshot(hostTabId);
                                  yield* initialize(Message.ViewIn.cases.Init.make({ tabs, closed, hostTabId, hostWindowId: Option.getOrUndefined(activeTab)?.windowId ?? browser.windows.WINDOW_ID_NONE, by: 0, phase: 'Latched', css }));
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
                                      ).pipe(Effect.andThen(initialize(Message.ViewIn.cases.Init.make({ hostTabId: i.hostTabId, hostWindowId: i.hostWindowId, by: i.by, phase: i.phase, css, tabs, closed }))), Effect.as({ ...i, view: Option.some({ send, close, port: rawPort }) })),
                                  ).pipe(Effect.filterOrElse(Function.identity, () => closePort));
                              }, Effect.catchNoSuchElement),
                    Painted: () =>
                        modifySession(
                            (s) => owns(s) && s.phase === 'Arming',
                            (s) => [sendChannel(s.host, Message.HostIn.cases.Reveal.make({ key: s.key })).pipe(Effect.andThen(send(Message.ViewIn.cases.Reveal.make({})))), Option.some({ ...s, phase: 'Holding' })],
                        ),
                    Resize: ({ panelBlock }) => sendVar('--panel-block', `${panelBlock}px`, owns),
                    Latched: () => modifySession(owns, (s) => [s.phase === 'Arming' ? sendChannel(s.host, Message.HostIn.cases.Reveal.make({ key: s.key })) : Effect.void, Option.some({ ...s, phase: 'Latched' })]),
                    Unlatched: () =>
                        modifySession(
                            (s) => owns(s) && s.phase === 'Latched',
                            (s) => [injectRelease(s.hostTabId, s.key), Option.some({ ...s, phase: 'Holding' })],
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
    yield* ExtensionEvents.handle(browser.tabs.onActivated, ({ windowId }) => capture.survey({ windowId }));
    yield* ExtensionEvents.handle(browser.windows.onFocusChanged, (windowId) => (windowId === browser.windows.WINDOW_ID_NONE ? Effect.void : capture.survey({ windowId })), { windowTypes: ['normal'] });
    yield* ExtensionEvents.handle(browser.tabs.onUpdated, (id, info, tab) => Effect.all([info.url === undefined ? Effect.void : updatePopup(id, info.url), tab.active && (info.status ?? info.url) !== undefined ? capture.schedule(tab) : Effect.void], UNBOUNDED));
    yield* ExtensionEvents.handle(browser.tabs.onCreated, (tab) => UndefinedOr.match(tab.id, { onUndefined: () => Effect.void, onDefined: (id) => updatePopup(id, tab.url) }));
    yield* ExtensionEvents.handle(browser.runtime.onStartup, () => Effect.all([readMaterial, syncAllPopups], UNBOUNDED));
    yield* ExtensionEvents.handle(browser.runtime.onExtensionLoaded, ({ reason }) => Effect.all([syncMaterial, syncAllPopups, capture.survey({ windowType: 'normal' }), reason === 'install' ? openMissingShortcuts : Effect.void], UNBOUNDED));
    yield* syncAllPopups;
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
