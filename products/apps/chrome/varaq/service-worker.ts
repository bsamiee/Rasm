import { Color } from '@rasm/color/color';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionEvents } from '@rasm/web-extension/events';
import { Scripting } from '@rasm/web-extension/scripting';
import { Storage } from '@rasm/web-extension/storage';
import { Array, Duration, Effect, Fiber, Function, MutableRef, Option, Record, Result, Schema, Stream, SynchronizedRef, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import type { RateLimiter } from 'effect/persistence';
import { Capture } from '#/capture';
import { Defaults } from '#/defaults';
import type manifest from '#/manifest.json';
import { Message } from '#/message';
import { path } from '#/overlay/host?script';
import { release } from '#/overlay/release?injection';
import { Tabs } from '#/tabs';
import surfaceCss from '#/overlay/surface.css?inline';

// --- [TYPES] ---------------------------------------------------------------------------

type Channel<A> = { readonly send: (message: A) => Effect.Effect<void>; readonly close: Effect.Effect<void> };
type Session = {
    readonly key: string;
    readonly hostTabId: number;
    readonly hostWindowId: number;
    readonly by: number;
    readonly held: boolean;
    readonly revealed: boolean;
    readonly latched: boolean;
    readonly host: Option.Option<Channel<typeof Message.HostIn.Type>>;
    readonly view: Option.Option<Channel<typeof Message.ViewIn.Type> & { readonly port: chrome.runtime.Port }>;
    readonly armFiber: Option.Option<Fiber.Fiber<void, never>>;
    readonly thumbFiber: Option.Option<Fiber.Fiber<void, never>>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;
const PORT_MODES: Record.ReadonlyRecord<string, typeof Message.Mode.Type> = { [Defaults.ports.switcher]: 'overlay', [Defaults.ports.popup]: 'popup' };
const POPUP_PATH = 'popup.html';
const BACKDROPS = [Color.of(Color.gamuts.sRGB.space, [0, 0, 0]), Color.of(Color.gamuts.sRGB.space, [1, 1, 1])] as const;
const SyncChanges = Schema.Record(Schema.String, Schema.Unknown);
const decodeSubframeRelease = Schema.decodeUnknownOption(Message.SubframeRelease);

// --- [OPERATIONS] ----------------------------------------------------------------------

const all = <E, R>(effects: readonly Effect.Effect<unknown, E, R>[]) => Effect.all(effects, { concurrency: 'unbounded', discard: true });
const maybe = <A, E, R>(opt: Option.Option<A>, fn: (value: A) => Effect.Effect<unknown, E, R>): Effect.Effect<void, E, R> => Option.match(opt, { onNone: () => Effect.void, onSome: (value) => Effect.asVoid(fn(value)) });
const sendChannel = <A>(channel: Option.Option<Channel<A>>, payload: A) => maybe(channel, ({ send }) => send(payload));
const closeChannel = <A>(channel: Option.Option<Channel<A>>, farewell: A) => maybe(channel, ({ send, close }) => send(farewell).pipe(Effect.andThen(close)));
const interruptOpt = (fiber: Option.Option<Fiber.Fiber<void, never>>) => maybe(fiber, Fiber.interrupt);
const injectRelease = (tabId: number, key: string) => Scripting.inject({ tabId, allFrames: true }, { kind: 'injection', func: release, args: [key] }).pipe(Effect.ignoreCause, Effect.forkDetach, Effect.asVoid);
const tabIdOrNone = (tab: Option.Option<chrome.tabs.Tab>): number => Option.match(tab, { onNone: () => browser.tabs.TAB_ID_NONE, onSome: ({ id }) => id ?? browser.tabs.TAB_ID_NONE });
const pair = (light: Color, dark: Color): string => `light-dark(${light.toCss()}, ${dark.toCss()})`;

const buildMaterialCss = ({ seed, accent }: typeof Defaults.Colors.Type): string => {
    const scheme = ColorScheme.derive({ seeds: { accent: seed }, variant: { _tag: 'Tonal', accent } }).pipe(
        Result.orElse(() => ColorScheme.derive({ seeds: { accent: Defaults.colors.seed }, variant: { _tag: 'Tonal', accent: Defaults.colors.accent } })),
        Result.getOrElse(() => ColorScheme.default),
    );
    return Result.match(Material.glass({ scheme, backdrops: BACKDROPS }), {
        onFailure: () => `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; } }`,
        onSuccess: ({ light, dark }) =>
            `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; --glass-start: ${pair(light.start, dark.start)}; --glass-end: ${pair(light.end, dark.end)}; --glass-opaque: ${pair(light.opaque, dark.opaque)}; --hairline: ${pair(light.hairline, dark.hairline)}; --specular-top: ${pair(light.specular, dark.specular)}; --ink: ${pair(light.ink, dark.ink)}; --ink-muted: ${pair(light.inkMuted, dark.inkMuted)}; --ring: ${pair(light.ring, dark.ring)}; --shadow-key: ${pair(scheme.light.shadowKey, scheme.dark.shadowKey)}; --shadow-ambient: ${pair(scheme.light.shadowAmbient, scheme.dark.shadowAmbient)}; } }`,
    });
};

const closeSession = (s: Session): Effect.Effect<void> =>
    all([
        interruptOpt(s.armFiber),
        interruptOpt(s.thumbFiber),
        closeChannel(s.host, Message.HostIn.cases.Close.make({ key: s.key })),
        closeChannel(s.view, Message.ViewIn.cases.Close.make({})),
        Effect.ignoreCause(ExtensionError.call('close subframe release', () => browser.tabs.sendMessage(s.hostTabId, { _tag: 'Close', key: s.key }))),
    ]);

const openMissingShortcuts = ExtensionError.call('extension commands', () => browser.commands.getAll(), { _tag: 'Unreadable' }).pipe(
    Effect.flatMap((cmds) => (cmds.some(({ name = '', shortcut }) => shortcut === '' && Record.has<string, number>(DIRECTIONS, name)) ? ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' })) : Effect.void)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const fork = Effect.runForkWith(yield* Effect.context<RateLimiter.RateLimiter>());
    const capture = yield* Capture.make;
    const active = yield* SynchronizedRef.make(Option.none<Session>());
    const materialRef = yield* SynchronizedRef.make(Option.none<string>());
    const fileAllowedRef = MutableRef.make(false);

    const run = <A, E>(effect: Effect.Effect<A, E, RateLimiter.RateLimiter>): void => {
        fork(Effect.ignoreCause(effect, { log: 'Warn' }));
    };
    const modifySession = <E = never>(pred: (s: Session) => boolean, upd: (s: Session) => readonly [Effect.Effect<void, E>, Option.Option<Session>]): Effect.Effect<void, E> =>
        active.pipe(
            SynchronizedRef.modify((cur) => cur.pipe(Option.filter(pred), Option.match({ onNone: (): readonly [Effect.Effect<void, E>, Option.Option<Session>] => [Effect.void, cur], onSome: upd }))),
            Effect.flatten,
        );
    const dropSession = (pred: (s: Session) => boolean) => modifySession(pred, (s) => [closeSession(s), Option.none()]);
    const attachToKey = <A>(key: string, build: (s: Session) => readonly [A, Session]): Effect.Effect<Option.Option<A>> =>
        SynchronizedRef.modify(active, (state) => {
            if (Option.isNone(state) || state.value.key !== key) {
                return [Option.none<A>(), state] as const;
            }
            const [out, next] = build(state.value);
            return [Option.some(out), Option.some(next)] as const;
        });
    const sendVar = (name: '--page-zoom' | '--panel-block', value: string, tabId?: number) =>
        active.pipe(
            SynchronizedRef.get,
            Effect.flatMap((cur) => maybe(tabId === undefined ? cur : Option.filter(cur, (s) => s.hostTabId === tabId), ({ host }) => sendChannel(host, Message.HostIn.cases.Var.make({ name, value })))),
        );

    const computeMaterial = Storage.getMany('sync', Defaults.colors, Defaults.Colors).pipe(
        Effect.orElseSucceed(() => Defaults.colors),
        Effect.map(buildMaterialCss),
        Effect.tap((css) => Effect.ignoreCause(Storage.set('session', { [Defaults.storage.material]: css }))),
    );
    const readMaterial: Effect.Effect<string> = SynchronizedRef.modifyEffect(materialRef, (cur) =>
        Option.isSome(cur)
            ? Effect.succeed([cur.value, cur] as const)
            : Storage.get('session', Defaults.storage.material, Schema.String).pipe(
                  Effect.orElseSucceed(Option.none<string>),
                  Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => computeMaterial })),
                  Effect.map((css) => [css, Option.some(css)] as const),
              ),
    );
    const syncMaterial = Effect.gen(function* () {
        const css = yield* computeMaterial;
        yield* SynchronizedRef.set(materialRef, Option.some(css));
        yield* maybe(yield* SynchronizedRef.get(active), ({ host, view }) => all([sendChannel(host, Message.HostIn.cases.Theme.make({ css: `${surfaceCss}\n${css}` })), sendChannel(view, Message.ViewIn.cases.Theme.make({ css }))]));
    });
    const updatePopup = (tabId: number, url: string | undefined) => Effect.ignoreCause(ExtensionError.call('set action popup', () => browser.action.setPopup({ tabId, popup: Tabs.isInjectableUrl(url, MutableRef.get(fileAllowedRef)) ? '' : POPUP_PATH })));
    const syncAllPopups = Effect.gen(function* () {
        MutableRef.set(fileAllowedRef, yield* ExtensionError.call('file scheme access', () => browser.extension.isAllowedFileSchemeAccess(), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Function.constFalse)));
        const tabs = yield* ExtensionError.call('query tabs for popup sync', () => browser.tabs.query({}), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Array.empty<chrome.tabs.Tab>));
        yield* Effect.forEach(tabs, (tab) => UndefinedOr.match(tab.id, { onUndefined: () => Effect.void, onDefined: (id) => updatePopup(id, tab.url) }), { concurrency: 'unbounded', discard: true });
    });
    const stepDirect = (hostTabId: number, by: number) => Tabs.snapshot(hostTabId).pipe(Effect.flatMap(({ tabs }) => maybe(Tabs.stepTarget(tabs, hostTabId, by), ({ id, windowId }) => Tabs.activate(id, windowId))));
    const stepAndClose = (s: Session) => [closeSession(s).pipe(Effect.andThen(stepDirect(s.hostTabId, s.by))), Option.none()] as const;
    const handleRelease = (key: string) =>
        modifySession(
            (s) => s.key === key && s.held && !s.latched,
            (s) => (s.revealed && Option.isSome(s.view) ? [s.view.value.send(Message.ViewIn.cases.Released.make({})), Option.some(s)] : stepAndClose(s)),
        );
    const arrive = (windowId: number) => all([capture.survey({ windowId }), Tabs.current.pipe(Effect.flatMap((t) => maybe(t, ({ id }) => (id === undefined ? Effect.void : Tabs.recordVisit(id)))))]);

    const invokeOverlay = Effect.fnUntraced(function* (tab: chrome.tabs.Tab, by: number, held: boolean) {
        yield* capture.schedule(tab);
        const hostTabId = tab.id ?? browser.tabs.TAB_ID_NONE;
        const materialCss = yield* readMaterial;
        const mounted = yield* SynchronizedRef.modifyEffect(
            active,
            Effect.fnUntraced(function* (current) {
                if (Option.isSome(current) && current.value.hostTabId === hostTabId) {
                    const s = current.value;
                    yield* all([sendChannel(s.view, Message.ViewIn.cases.Step.make({ by })), held && s.latched ? injectRelease(hostTabId, s.key) : Effect.void]);
                    return [Option.none<{ readonly key: string; readonly previous: Option.Option<Session> }>(), Option.some<Session>({ ...s, by: s.revealed ? s.by : s.by + by, held: held || s.held, latched: held ? false : s.latched })] as const;
                }
                const key = SecureRandom.uuidV7Unsafe();
                const reveal = modifySession(
                    (i) => i.key === key && !i.revealed,
                    (i) => [all([sendChannel(i.host, Message.HostIn.cases.Reveal.make({ key })), sendChannel(i.view, Message.ViewIn.cases.Reveal.make({}))]), Option.some({ ...i, revealed: true })],
                );
                const armFiber = held ? Option.some(yield* Duration.millis(Defaults.armDelayMs).pipe(Effect.sleep, Effect.andThen(reveal), Effect.forkDetach)) : Option.none<Fiber.Fiber<void, never>>();
                return [Option.some({ key, previous: current }), Option.some<Session>({ key, hostTabId, hostWindowId: tab.windowId, by, held, revealed: !held, latched: !held, host: Option.none(), view: Option.none(), armFiber, thumbFiber: Option.none() })] as const;
            }),
        );
        if (Option.isNone(mounted)) {
            return;
        }
        const { key, previous } = mounted.value;
        yield* maybe(previous, closeSession);
        const injected = yield* Scripting.inject({ tabId: hostTabId, frameIds: [0] }, { kind: 'script', file: path }).pipe(Effect.result);
        if (Result.isFailure(injected)) {
            yield* all([Effect.ignoreCause(ExtensionError.call('restore popup fallback', () => browser.action.setPopup({ tabId: hostTabId, popup: POPUP_PATH }))), dropSession((s) => s.key === key), stepDirect(hostTabId, by)]);
            return;
        }
        if (held) {
            yield* injectRelease(hostTabId, key);
        }
        yield* Effect.gen(function* () {
            const rawPort = yield* Effect.try({ try: () => browser.tabs.connect(hostTabId, { name: Defaults.ports.host, frameId: 0 }), catch: ExtensionError.from({ _tag: 'Unavailable' }, Defaults.ports.host) });
            const host = yield* Scripting.port(rawPort, Message.HostOut, { outgoing: Message.HostIn });
            const channel: Channel<typeof Message.HostIn.Type> = { send: (p) => Effect.ignoreCause(host.send(p)), close: Effect.sync(() => rawPort.disconnect()).pipe(Effect.ignoreCause) };
            const openPayload = yield* attachToKey(key, (i) => [
                Message.HostIn.cases.Open.make({ key, src: browser.runtime.getURL(`switcher/page.html#${key}`), title: browser.i18n.getMessage('switcher'), style: `--page-zoom:${injected.success.zoom};--panel-block:${Defaults.panelBlock}px`, css: `${surfaceCss}\n${materialCss}`, reveal: i.revealed }),
                { ...i, host: Option.some(channel) },
            ]);
            if (Option.isSome(openPayload)) {
                yield* channel.send(openPayload.value);
                yield* host.messages.pipe(
                    Stream.runForEach(
                        Message.HostOut.match({
                            Mounted: () => Effect.void,
                            Blurred: (m) => modifySession((i) => i.key === m.key, stepAndClose),
                            Released: (m) => handleRelease(m.key),
                            Dismissed: (m) => dropSession((s) => s.key === m.key),
                        }),
                    ),
                    Effect.ignoreCause,
                );
            }
        }).pipe(Effect.scoped, Effect.ensuring(dropSession((s) => s.key === key)), Effect.forkDetach);
    });

    yield* Storage.changes('sync', SyncChanges).pipe(
        Stream.runForEach(() => syncMaterial),
        Effect.ignoreCause({ log: 'Warn' }),
        Effect.forkDetach,
    );
    yield* ExtensionEvents.handle(browser.tabs.onZoomChange, ({ tabId, newZoomFactor }) => sendVar('--page-zoom', `${newZoomFactor}`, tabId));
    yield* ExtensionEvents.listen(browser.commands.onCommand, (command, tab) => {
        const direction = Record.get<string, number>(DIRECTIONS, command);
        if (Option.isNone(direction)) {
            return;
        }
        if (tab?.id !== undefined && Tabs.isInjectableUrl(tab.url, MutableRef.get(fileAllowedRef))) {
            run(invokeOverlay(tab, direction.value, true));
            return;
        }
        run(Effect.tryPromise({ try: () => browser.action.openPopup(tab === undefined ? undefined : { windowId: tab.windowId }), catch: Function.constVoid }).pipe(Effect.catch(() => stepDirect(tab?.id ?? browser.tabs.TAB_ID_NONE, direction.value))));
    });
    yield* ExtensionEvents.handle(browser.action.onClicked, (tab) => invokeOverlay(tab, DIRECTIONS['cycle-forward'], false));
    yield* ExtensionEvents.handle(browser.runtime.onConnect, (rawPort) =>
        maybe(Record.get(PORT_MODES, rawPort.name), (mode) =>
            Effect.gen(function* () {
                const popupThumbs = MutableRef.make(Option.none<Fiber.Fiber<void, never>>());
                const view = yield* Scripting.port(rawPort, Message.ViewOut, { outgoing: Message.ViewIn });
                const send = (p: typeof Message.ViewIn.Type): Effect.Effect<void> => Effect.ignoreCause(view.send(p));
                const closePort = Effect.sync(() => rawPort.disconnect()).pipe(Effect.ignoreCause);
                const closePopup = popupThumbs.pipe(MutableRef.getAndSet(Option.none()), interruptOpt);
                const closeActive = mode === 'popup' ? closePopup.pipe(Effect.andThen(closePort)) : dropSession(Function.constTrue);
                const onView = Message.ViewOut.match({
                    Ready: Effect.fnUntraced(function* ({ key }) {
                        const [activeTab, current, materialCss] = yield* Effect.all([Tabs.current, SynchronizedRef.get(active), readMaterial], { concurrency: 'unbounded' });
                        const session = mode === 'overlay' ? Option.filter(current, (s) => s.key === key) : Option.none();
                        if (mode === 'overlay' && Option.isNone(session)) {
                            yield* send(Message.ViewIn.cases.Close.make({})).pipe(Effect.andThen(closePort));
                            return;
                        }
                        const hostTabId = Option.match(session, { onSome: ({ hostTabId: id }) => id, onNone: () => tabIdOrNone(activeTab) });
                        const hostWindowId = Option.match(session, { onSome: ({ hostWindowId: id }) => id, onNone: () => Option.match(activeTab, { onNone: () => browser.windows.WINDOW_ID_NONE, onSome: ({ windowId }) => windowId }) });
                        const { tabs, closed } = yield* Tabs.snapshot(hostTabId);
                        const thumbFiber = yield* capture
                            .stream(
                                tabs.map(({ url }) => url),
                                (url, blob) => send(Message.ViewIn.cases.Thumb.make({ url, blob })),
                            )
                            .pipe(Effect.ignoreCause, Effect.forkDetach);
                        if (mode === 'popup') {
                            MutableRef.set(popupThumbs, Option.some(thumbFiber));
                            yield* send(Message.ViewIn.cases.Init.make({ hostTabId, hostWindowId, by: 0, held: false, revealed: true, css: materialCss, tabs, closed }));
                            return;
                        }
                        const init = yield* attachToKey(key, (i) => [
                            Message.ViewIn.cases.Init.make({ hostTabId: i.hostTabId, hostWindowId: i.hostWindowId, by: i.by, held: i.held, revealed: i.revealed, css: materialCss, tabs, closed }),
                            { ...i, view: Option.some({ send, close: closePort, port: rawPort }), thumbFiber: Option.some(thumbFiber) },
                        ]);
                        yield* Option.match(init, { onNone: () => Fiber.interrupt(thumbFiber).pipe(Effect.andThen(closePort)), onSome: send });
                    }),
                    Resize: ({ panelBlock }) => sendVar('--panel-block', `${panelBlock}px`),
                    Latched: () => modifySession(Function.constTrue, (s) => [interruptOpt(s.armFiber).pipe(Effect.andThen(s.revealed ? Effect.void : sendChannel(s.host, Message.HostIn.cases.Reveal.make({ key: s.key })))), Option.some({ ...s, latched: true, revealed: true })]),
                    Unlatched: () => modifySession(Function.constTrue, (s) => [!s.held || s.latched ? injectRelease(s.hostTabId, s.key) : Effect.void, Option.some({ ...s, held: true, latched: false })]),
                    Commit: ({ target }) => closeActive.pipe(Effect.andThen(Message.Target.match(target, { Tab: ({ tabId, windowId }) => Tabs.activate(tabId, windowId), Closed: ({ sessionId }) => Tabs.restoreClosed(sessionId) }))),
                    Cancel: () => closeActive,
                    Action: Effect.fnUntraced(function* (action) {
                        const [current, activeTab] = yield* Effect.all([SynchronizedRef.get(active), Tabs.current], { concurrency: 'unbounded' });
                        const hostTabId = Option.match(current, { onSome: ({ hostTabId: id }) => id, onNone: () => tabIdOrNone(activeTab) });
                        yield* Tabs.perform(action, hostTabId);
                        yield* send(Message.ViewIn.cases.Updated.make(yield* Tabs.snapshot(hostTabId)));
                    }),
                });
                yield* view.messages.pipe(Stream.runForEach(onView), Effect.ensuring(mode === 'popup' ? closePopup : dropSession((s) => Option.exists(s.view, ({ port }) => port === rawPort))));
            }).pipe(Effect.scoped),
        ),
    );
    yield* ExtensionEvents.handle(browser.runtime.onMessage, (m: unknown) => maybe(decodeSubframeRelease(m), ({ key }) => handleRelease(key)));
    yield* ExtensionEvents.handle(browser.tabs.onActivated, ({ windowId }) => arrive(windowId));
    yield* ExtensionEvents.handle(browser.windows.onFocusChanged, (id) => (id === browser.windows.WINDOW_ID_NONE ? Effect.void : arrive(id)), { windowTypes: ['normal'] });
    yield* ExtensionEvents.handle(browser.tabs.onUpdated, (id, info, tab) => all([info.url === undefined ? Effect.void : updatePopup(id, info.url), tab.active && (info.status ?? info.url) !== undefined ? capture.schedule(tab) : Effect.void]));
    yield* ExtensionEvents.handle(browser.tabs.onCreated, (tab) => UndefinedOr.match(tab.id, { onUndefined: () => Effect.void, onDefined: (id) => updatePopup(id, tab.url) }));
    yield* ExtensionEvents.handle(browser.tabs.onRemoved, Tabs.removeVisit);
    yield* ExtensionEvents.handle(browser.runtime.onStartup, () => all([readMaterial, syncAllPopups]));
    yield* ExtensionEvents.handle(browser.runtime.onExtensionLoaded, ({ reason }) => all([syncMaterial, syncAllPopups, capture.survey({ windowType: 'normal' }), reason === 'install' ? openMissingShortcuts : Effect.void]));
    yield* syncAllPopups;
    return yield* Effect.never;
}).pipe(Effect.provide(Capture.limiterLayer), Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
