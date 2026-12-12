import { Color } from '@rasm/color/color';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ExtensionError } from '@rasm/web-extension/errors';
import { Scripting } from '@rasm/web-extension/scripting';
import { Storage } from '@rasm/web-extension/storage';
import { Array, Duration, Effect, Fiber, Function, MutableRef, Option, Predicate, Record, Result, Schema, Stream, SynchronizedRef, UndefinedOr } from 'effect';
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

type PortSender<A> = (message: A) => Effect.Effect<void>;

type Session = {
    readonly key: string;
    readonly hostTabId: number;
    readonly hostWindowId: number;
    readonly by: number;
    readonly held: boolean;
    readonly revealed: boolean;
    readonly latched: boolean;
    readonly hostSend: Option.Option<PortSender<typeof Message.HostIn.Type>>;
    readonly hostClose: Option.Option<Effect.Effect<void>>;
    readonly viewSend: Option.Option<PortSender<typeof Message.ViewIn.Type>>;
    readonly viewClose: Option.Option<Effect.Effect<void>>;
    readonly viewPort: Option.Option<chrome.runtime.Port>;
    readonly armFiber: Option.Option<Fiber.Fiber<void, never>>;
    readonly thumbFiber: Option.Option<Fiber.Fiber<void, never>>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;
const POPUP_PATH = 'popup.html';
const BACKDROPS = [Color.of(Color.gamuts.sRGB.space, [0, 0, 0]), Color.of(Color.gamuts.sRGB.space, [1, 1, 1])] as const;
const SyncChanges = Schema.Record(Schema.String, Schema.Unknown);
const decodeColors = Schema.decodeUnknownOption(Defaults.Colors);
const decodeSubframeRelease = Schema.decodeUnknownOption(Message.SubframeRelease);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostCss = (materialCss: string): string => `${surfaceCss}\n${materialCss}${browser.extension.inIncognitoContext ? '\n@layer reset { :host > [popover] { color-scheme: dark; } }' : ''}`;

const buildMaterialCss = ({ seed, accent }: typeof Defaults.Colors.Type): string => {
    const scheme = ColorScheme.derive({ seeds: { accent: seed }, variant: { _tag: 'Tonal', accent } }).pipe(
        Result.orElse(() => ColorScheme.derive({ seeds: { accent: Defaults.colors.seed }, variant: { _tag: 'Tonal', accent: Defaults.colors.accent } })),
        Result.getOrElse(() => ColorScheme.default),
    );
    const pair = (light: Color, dark: Color): string => `light-dark(${light.toCss()}, ${dark.toCss()})`;
    return Result.match(Material.glass({ scheme, backdrops: BACKDROPS }), {
        onFailure: () => `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; } }`,
        onSuccess: ({ light, dark }) =>
            `@layer tokens { :root, :host > [popover] { --seed: ${seed}; --accent: ${accent}; --glass-start: ${pair(light.start, dark.start)}; --glass-end: ${pair(light.end, dark.end)}; --glass-opaque: ${pair(light.opaque, dark.opaque)}; --hairline: ${pair(light.hairline, dark.hairline)}; --specular-top: ${pair(light.specular, dark.specular)}; --ink: ${pair(light.ink, dark.ink)}; --ink-muted: ${pair(light.inkMuted, dark.inkMuted)}; --ring: ${pair(light.ring, dark.ring)}; --shadow-key: ${pair(scheme.light.shadowKey, scheme.dark.shadowKey)}; --shadow-ambient: ${pair(scheme.light.shadowAmbient, scheme.dark.shadowAmbient)}; } }`,
    });
};

const sendOpt = <A>(sender: Option.Option<PortSender<A>>, payload: A): Effect.Effect<void> =>
    sender.pipe(
        Option.map((send) => send(payload)),
        Effect.transposeOption,
        Effect.asVoid,
    );

const interruptOpt = (fiber: Option.Option<Fiber.Fiber<void, never>>): Effect.Effect<void> =>
    fiber.pipe(
        Option.map((running) => Fiber.interrupt(running)),
        Effect.transposeOption,
        Effect.asVoid,
    );

const closeSessionResources = (session: Session): Effect.Effect<void> =>
    Effect.all(
        [
            interruptOpt(session.armFiber),
            interruptOpt(session.thumbFiber),
            sendOpt(session.hostSend, Message.HostIn.cases.Close.make({ key: session.key })).pipe(Effect.andThen(session.hostClose.pipe(Effect.transposeOption, Effect.asVoid))),
            sendOpt(session.viewSend, Message.ViewIn.cases.Close.make({})).pipe(Effect.andThen(session.viewClose.pipe(Effect.transposeOption, Effect.asVoid))),
            Effect.ignoreCause(ExtensionError.call('close subframe release', () => browser.tabs.sendMessage(session.hostTabId, { _tag: 'Close', key: session.key }))),
        ],
        { concurrency: 'unbounded', discard: true },
    );

const injectRelease = (tabId: number, key: string): Effect.Effect<void> => Scripting.inject({ tabId, allFrames: true }, { kind: 'injection', func: release, args: [key] }).pipe(Effect.ignoreCause, Effect.forkDetach, Effect.asVoid);

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const services = yield* Effect.context<RateLimiter.RateLimiter>();
    const fork = Effect.runForkWith(services);
    const capture = yield* Capture.make;
    const active = yield* SynchronizedRef.make(Option.none<Session>());
    const materialRef = yield* SynchronizedRef.make(Option.none<string>());
    const fileAllowedRef = MutableRef.make(false);

    const run = <A, E>(effect: Effect.Effect<A, E, RateLimiter.RateLimiter>): void => {
        fork(Effect.ignoreCause(effect, { log: 'Warn' }));
    };

    const modifySession = <E = never>(predicate: (session: Session) => boolean, update: (session: Session) => readonly [Effect.Effect<void, E>, Option.Option<Session>]): Effect.Effect<void, E> =>
        active.pipe(
            SynchronizedRef.modify((current) => current.pipe(Option.filter(predicate), Option.match({ onNone: (): readonly [Effect.Effect<void, E>, Option.Option<Session>] => [Effect.void, current], onSome: update }))),
            Effect.flatten,
        );

    const computeMaterial = Effect.gen(function* () {
        const stored = yield* ExtensionError.call('sync colors', () => browser.storage.sync.get(Defaults.colors), { _tag: 'Unreadable' }).pipe(
            Effect.map((raw) => Option.getOrElse(decodeColors(raw), () => Defaults.colors)),
            Effect.orElseSucceed(() => Defaults.colors),
        );
        const css = buildMaterialCss(stored);
        yield* Effect.ignoreCause(ExtensionError.call('session material cache', () => browser.storage.session.set({ [Defaults.storage.material]: css })));
        return css;
    });

    const readMaterial: Effect.Effect<string> = SynchronizedRef.modifyEffect(
        materialRef,
        Option.match({
            onSome: (cached) => Effect.succeed([cached, Option.some(cached)] as const),
            onNone: () =>
                ExtensionError.call('read cached material', () => browser.storage.session.get<Record.ReadonlyRecord<string, unknown>>(Defaults.storage.material), { _tag: 'Unreadable' }).pipe(
                    Effect.map((held) => Option.liftPredicate(held[Defaults.storage.material], Predicate.isString)),
                    Effect.orElseSucceed(Option.none<string>),
                    Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => computeMaterial })),
                    Effect.map((css) => [css, Option.some(css)] as const),
                ),
        }),
    );

    const syncMaterial = Effect.gen(function* () {
        const css = yield* computeMaterial;
        yield* SynchronizedRef.set(materialRef, Option.some(css));
        const current = yield* SynchronizedRef.get(active);
        yield* current.pipe(
            Option.map((session) =>
                Effect.all([sendOpt(session.hostSend, Message.HostIn.cases.Theme.make({ css: hostCss(css) })), sendOpt(session.viewSend, Message.ViewIn.cases.Theme.make({ materialCss: css }))], {
                    concurrency: 'unbounded',
                    discard: true,
                }),
            ),
            Effect.transposeOption,
            Effect.asVoid,
        );
    });

    const updatePopupForTab = (tabId: number, url: string | undefined): Effect.Effect<void> => Effect.ignoreCause(ExtensionError.call('set action popup', () => browser.action.setPopup({ tabId, popup: Tabs.isInjectableUrl(url, MutableRef.get(fileAllowedRef)) ? '' : POPUP_PATH })));

    const syncAllPopups = Effect.gen(function* () {
        const allowed = yield* ExtensionError.call('file scheme access', () => browser.extension.isAllowedFileSchemeAccess(), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Function.constFalse));
        MutableRef.set(fileAllowedRef, allowed);
        const tabs = yield* ExtensionError.call('query tabs for popup sync', () => browser.tabs.query({}), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Array.empty<chrome.tabs.Tab>));
        yield* Effect.forEach(tabs, (tab) => UndefinedOr.match(tab.id, { onUndefined: () => Effect.void, onDefined: (id) => updatePopupForTab(id, tab.url) }), { concurrency: 'unbounded', discard: true });
    });

    const stepDirect = Effect.fnUntraced(function* (hostTabId: number, by: number) {
        const { tabs } = yield* Tabs.snapshot(hostTabId);
        yield* Tabs.stepTarget(tabs, hostTabId, by).pipe(
            Option.map(({ id, windowId }) => Tabs.activate(id, windowId)),
            Effect.transposeOption,
            Effect.asVoid,
        );
    });

    const closeIfKey = (key: string) =>
        modifySession(
            (session) => session.key === key,
            (session) => [closeSessionResources(session), Option.none()],
        );

    const closeActive = (mode: typeof Message.Mode.Type, popupThumbs: MutableRef.MutableRef<Option.Option<Fiber.Fiber<void, never>>>, closePopup: Effect.Effect<void>) =>
        mode === 'popup' ? popupThumbs.pipe(MutableRef.getAndSet(Option.none()), interruptOpt, Effect.andThen(closePopup)) : modifySession(Function.constTrue, (session) => [closeSessionResources(session), Option.none()]);

    const handleRelease = (key: string) =>
        modifySession(
            (session) => session.key === key && session.held && !session.latched,
            (session) => (session.revealed && Option.isSome(session.viewSend) ? [session.viewSend.value(Message.ViewIn.cases.Released.make({})), Option.some(session)] : [closeSessionResources(session).pipe(Effect.andThen(stepDirect(session.hostTabId, session.by))), Option.none()]),
        );

    const streamThumbs = (tabs: readonly (typeof Message.ViewIn.cases.Init.fields.tabs.Type)[number][], send: PortSender<typeof Message.ViewIn.Type>) =>
        Effect.forkDetach(
            capture
                .stream(
                    tabs.map(({ url }) => url).filter((url) => url.length > 0),
                    (url, blob) => send(Message.ViewIn.cases.Thumb.make({ url, blob })),
                )
                .pipe(Effect.ignoreCause),
        );

    const invokeOverlay = Effect.fnUntraced(function* (tab: chrome.tabs.Tab, by: number, held: boolean) {
        yield* capture.schedule(tab);
        const hostTabId = tab.id ?? browser.tabs.TAB_ID_NONE;
        const materialCss = yield* readMaterial;
        const effect = yield* SynchronizedRef.modifyEffect(
            active,
            Effect.fnUntraced(function* (current) {
                return yield* current.pipe(
                    Option.filter((session) => session.hostTabId === hostTabId),
                    Option.match({
                        onSome: (session) => {
                            const unlatching = held && session.latched;
                            const next: Session = {
                                ...session,
                                by: session.revealed ? session.by : session.by + by,
                                held: held || session.held,
                                latched: held ? false : session.latched,
                            };
                            const step = Effect.all([sendOpt(session.viewSend, Message.ViewIn.cases.Step.make({ by })), unlatching ? injectRelease(hostTabId, session.key) : Effect.void], { concurrency: 'unbounded', discard: true });
                            return Effect.succeed([step, Option.some(next)] as const);
                        },
                        onNone: Effect.fnUntraced(function* () {
                            const teardownPrev = current.pipe(Option.map(closeSessionResources), Effect.transposeOption, Effect.asVoid);
                            const key = SecureRandom.uuidV7Unsafe();
                            const armFiber = held
                                ? Option.some(
                                      yield* Duration.millis(Defaults.armDelayMs).pipe(
                                          Effect.sleep,
                                          Effect.andThen(
                                              modifySession(
                                                  (item) => item.key === key && !item.revealed,
                                                  (item) => [Effect.all([sendOpt(item.hostSend, Message.HostIn.cases.Reveal.make({ key })), sendOpt(item.viewSend, Message.ViewIn.cases.Reveal.make({}))], { concurrency: 'unbounded', discard: true }), Option.some({ ...item, revealed: true })],
                                              ),
                                          ),
                                          Effect.forkDetach,
                                      ),
                                  )
                                : Option.none<Fiber.Fiber<void, never>>();
                            const session: Session = {
                                key,
                                hostTabId,
                                hostWindowId: tab.windowId,
                                by,
                                held,
                                revealed: !held,
                                latched: !held,
                                hostSend: Option.none(),
                                hostClose: Option.none(),
                                viewSend: Option.none(),
                                viewClose: Option.none(),
                                viewPort: Option.none(),
                                armFiber,
                                thumbFiber: Option.none(),
                            };
                            const mount = Effect.gen(function* () {
                                yield* teardownPrev;
                                const injected = yield* Scripting.inject({ tabId: hostTabId, frameIds: [0] }, { kind: 'script', file: path }).pipe(Effect.result);
                                yield* Result.match(injected, {
                                    onFailure: () => Effect.all([Effect.ignoreCause(ExtensionError.call('restore popup fallback', () => browser.action.setPopup({ tabId: hostTabId, popup: POPUP_PATH }))), closeIfKey(key), stepDirect(hostTabId, by)], { concurrency: 'unbounded', discard: true }),
                                    onSuccess: ({ zoom }) =>
                                        (held ? injectRelease(hostTabId, key) : Effect.void).pipe(
                                            Effect.andThen(
                                                Effect.gen(function* () {
                                                    const rawPort = yield* Effect.try({
                                                        try: () => browser.tabs.connect(hostTabId, { name: Defaults.ports.host, frameId: 0 }),
                                                        catch: ExtensionError.from({ _tag: 'Unavailable' }, Defaults.ports.host),
                                                    });
                                                    const host = yield* Scripting.port(rawPort, Message.HostOut, { outgoing: Message.HostIn });
                                                    const send: PortSender<typeof Message.HostIn.Type> = (payload) => Effect.ignoreCause(host.send(payload));
                                                    const close = Effect.sync(() => rawPort.disconnect()).pipe(Effect.ignoreCause);
                                                    const openPayload = yield* SynchronizedRef.modify(active, (state) =>
                                                        state.pipe(
                                                            Option.filter((item) => item.key === key),
                                                            Option.match({
                                                                onNone: () => [Option.none<typeof Message.HostIn.Type>(), state] as const,
                                                                onSome: (item) =>
                                                                    [
                                                                        Option.some(
                                                                            Message.HostIn.cases.Open.make({
                                                                                key,
                                                                                src: browser.runtime.getURL(`switcher/page.html#${key}`),
                                                                                title: browser.i18n.getMessage('switcher'),
                                                                                style: `--page-zoom:${zoom};--panel-block:${Defaults.panelBlock}px`,
                                                                                css: hostCss(materialCss),
                                                                                reveal: item.revealed,
                                                                            }),
                                                                        ),
                                                                        Option.some({ ...item, hostSend: Option.some(send), hostClose: Option.some(close) }),
                                                                    ] as const,
                                                            }),
                                                        ),
                                                    );
                                                    if (Option.isSome(openPayload)) {
                                                        yield* send(openPayload.value);
                                                        yield* host.messages.pipe(
                                                            Stream.runForEach(
                                                                Message.HostOut.match({
                                                                    Mounted: () => Effect.void,
                                                                    Blurred: ({ key: msgKey }) =>
                                                                        modifySession(
                                                                            (item) => item.key === msgKey,
                                                                            (item) => [closeSessionResources(item).pipe(Effect.andThen(stepDirect(item.hostTabId, item.by))), Option.none()],
                                                                        ),
                                                                    Released: ({ key: msgKey }) => handleRelease(msgKey),
                                                                    Dismissed: ({ key: msgKey }) => closeIfKey(msgKey),
                                                                }),
                                                            ),
                                                            Effect.ignoreCause,
                                                        );
                                                    }
                                                }).pipe(Effect.scoped, Effect.ensuring(closeIfKey(key)), Effect.forkDetach),
                                            ),
                                            Effect.asVoid,
                                        ),
                                });
                            });
                            return [mount, Option.some(session)] as const;
                        }),
                    }),
                );
            }),
        );
        yield* effect;
    });

    const wireViewPort = (rawPort: chrome.runtime.Port, mode: typeof Message.Mode.Type): void =>
        run(
            Effect.gen(function* () {
                const popupThumbs = MutableRef.make(Option.none<Fiber.Fiber<void, never>>());
                const view = yield* Scripting.port(rawPort, Message.ViewOut, { outgoing: Message.ViewIn });
                const send: PortSender<typeof Message.ViewIn.Type> = (payload) => Effect.ignoreCause(view.send(payload));
                const closePort = Effect.sync(() => rawPort.disconnect()).pipe(Effect.ignoreCause);
                const onDisconnect =
                    mode === 'popup'
                        ? popupThumbs.pipe(MutableRef.getAndSet(Option.none()), interruptOpt)
                        : modifySession(
                              (session) => Option.contains(session.viewPort, rawPort),
                              (session) => [closeSessionResources(session), Option.none()],
                          );
                yield* view.messages.pipe(
                    Stream.runForEach(
                        Message.ViewOut.match({
                            Ready: ({ key }) =>
                                mode === 'popup'
                                    ? Effect.gen(function* () {
                                          const [activeTab, materialCss] = yield* Effect.all([Tabs.current, readMaterial], { concurrency: 'unbounded' });
                                          const hostTabId = Option.match(activeTab, { onNone: () => browser.tabs.TAB_ID_NONE, onSome: ({ id }) => id ?? browser.tabs.TAB_ID_NONE });
                                          const hostWindowId = Option.match(activeTab, { onNone: () => browser.windows.WINDOW_ID_NONE, onSome: ({ windowId }) => windowId });
                                          const { tabs, closed } = yield* Tabs.snapshot(hostTabId);
                                          yield* send(Message.ViewIn.cases.Init.make({ key, mode: 'popup', hostTabId, hostWindowId, by: 0, held: false, revealed: true, materialCss, tabs, closed }));
                                          MutableRef.set(popupThumbs, Option.some(yield* streamThumbs(tabs, send)));
                                      })
                                    : Effect.gen(function* () {
                                          const matched = Option.filter(yield* SynchronizedRef.get(active), (session) => session.key === key);
                                          yield* Option.match(matched, {
                                              onNone: () => send(Message.ViewIn.cases.Close.make({})).pipe(Effect.andThen(closePort)),
                                              onSome: Effect.fnUntraced(function* (session) {
                                                  const [{ tabs, closed }, materialCss] = yield* Effect.all([Tabs.snapshot(session.hostTabId), readMaterial], { concurrency: 'unbounded' });
                                                  const thumbFiber = yield* streamThumbs(tabs, send);
                                                  const init = yield* SynchronizedRef.modify(active, (state) =>
                                                      state.pipe(
                                                          Option.filter((item) => item.key === key),
                                                          Option.match({
                                                              onNone: () => [Option.none<typeof Message.ViewIn.Type>(), state] as const,
                                                              onSome: (item) =>
                                                                  [
                                                                      Option.some(Message.ViewIn.cases.Init.make({ key, mode: 'overlay', hostTabId: item.hostTabId, hostWindowId: item.hostWindowId, by: item.by, held: item.held, revealed: item.revealed, materialCss, tabs, closed })),
                                                                      Option.some({ ...item, viewSend: Option.some(send), viewClose: Option.some(closePort), viewPort: Option.some(rawPort), thumbFiber: Option.some(thumbFiber) }),
                                                                  ] as const,
                                                          }),
                                                      ),
                                                  );
                                                  yield* Option.match(init, { onNone: () => Fiber.interrupt(thumbFiber).pipe(Effect.andThen(closePort)), onSome: send });
                                              }),
                                          });
                                      }),
                            Resize: ({ panelBlock }) =>
                                active.pipe(
                                    SynchronizedRef.get,
                                    Effect.flatMap((current) =>
                                        current.pipe(
                                            Option.map(({ hostSend }) => sendOpt(hostSend, Message.HostIn.cases.Var.make({ name: '--panel-block', value: `${panelBlock}px` }))),
                                            Effect.transposeOption,
                                            Effect.asVoid,
                                        ),
                                    ),
                                ),
                            Latched: () =>
                                modifySession(Function.constTrue, (session) => [interruptOpt(session.armFiber).pipe(Effect.andThen(session.revealed ? Effect.void : sendOpt(session.hostSend, Message.HostIn.cases.Reveal.make({ key: session.key })))), Option.some({ ...session, latched: true, revealed: true })]),
                            Unlatched: () => modifySession(Function.constTrue, (session) => [!session.held || session.latched ? injectRelease(session.hostTabId, session.key) : Effect.void, Option.some({ ...session, held: true, latched: false })]),
                            Commit: ({ target }) => closeActive(mode, popupThumbs, closePort).pipe(Effect.andThen(Message.Target.match(target, { Tab: ({ tabId, windowId }) => Tabs.activate(tabId, windowId), Closed: ({ sessionId }) => Tabs.restoreClosed(sessionId) }))),
                            Cancel: () => closeActive(mode, popupThumbs, closePort),
                            Action: Effect.fnUntraced(function* (action) {
                                const [current, activeTab] = yield* Effect.all([SynchronizedRef.get(active), Tabs.current], { concurrency: 'unbounded' });
                                const hostTabId = Option.match(current, {
                                    onSome: ({ hostTabId: id }) => id,
                                    onNone: () => Option.match(activeTab, { onNone: () => browser.tabs.TAB_ID_NONE, onSome: ({ id }) => id ?? browser.tabs.TAB_ID_NONE }),
                                });
                                yield* Tabs.perform(action, hostTabId);
                                const { tabs, closed } = yield* Tabs.snapshot(hostTabId);
                                yield* send(Message.ViewIn.cases.Updated.make({ tabs, closed }));
                            }),
                        }),
                    ),
                    Effect.ensuring(onDisconnect),
                );
            }).pipe(Effect.scoped),
        );

    const arrive = (windowId: number): void => {
        run(capture.survey({ windowId }));
        run(
            Tabs.current.pipe(
                Effect.flatMap((tab) =>
                    tab.pipe(
                        Option.flatMapNullishOr(({ id }) => id),
                        Option.map(Tabs.recordVisit),
                        Effect.transposeOption,
                        Effect.asVoid,
                    ),
                ),
            ),
        );
    };

    yield* Effect.forkDetach(
        Storage.changes('sync', SyncChanges).pipe(
            Stream.runForEach(() => syncMaterial),
            Effect.ignoreCause({ log: 'Warn' }),
        ),
    );

    browser.tabs.onZoomChange.addListener(({ tabId, newZoomFactor }) =>
        run(
            active.pipe(
                SynchronizedRef.get,
                Effect.flatMap((current) =>
                    current.pipe(
                        Option.filter(({ hostTabId }) => hostTabId === tabId),
                        Option.map(({ hostSend }) => sendOpt(hostSend, Message.HostIn.cases.Var.make({ name: '--page-zoom', value: `${newZoomFactor}` }))),
                        Effect.transposeOption,
                        Effect.asVoid,
                    ),
                ),
            ),
        ),
    );

    browser.commands.onCommand.addListener((command, tab) => {
        const direction = Record.get<string, number>(DIRECTIONS, command);
        if (Option.isNone(direction)) {
            return;
        }
        const by = direction.value;
        if (tab?.id !== undefined && Tabs.isInjectableUrl(tab.url, MutableRef.get(fileAllowedRef))) {
            run(invokeOverlay(tab, by, true));
            return;
        }
        const popup = browser.action.openPopup(tab === undefined ? undefined : { windowId: tab.windowId });
        run(Effect.tryPromise({ try: () => popup, catch: Function.constVoid }).pipe(Effect.catch(() => stepDirect(tab?.id ?? browser.tabs.TAB_ID_NONE, by))));
    });

    browser.action.onClicked.addListener((tab) => run(invokeOverlay(tab, DIRECTIONS['cycle-forward'], false)));

    browser.runtime.onConnect.addListener((port) => {
        if (port.name === Defaults.ports.switcher) {
            wireViewPort(port, 'overlay');
            return;
        }
        if (port.name === Defaults.ports.popup) {
            wireViewPort(port, 'popup');
        }
    });

    browser.runtime.onMessage.addListener((message: unknown) => {
        const decoded = decodeSubframeRelease(message);
        if (Option.isSome(decoded)) {
            run(handleRelease(decoded.value.key));
        }
    });

    browser.tabs.onActivated.addListener(({ windowId }) => arrive(windowId));

    browser.windows.onFocusChanged.addListener(
        (windowId) => {
            if (windowId !== browser.windows.WINDOW_ID_NONE) {
                arrive(windowId);
            }
        },
        { windowTypes: ['normal'] },
    );

    browser.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
        if (changeInfo.url !== undefined) {
            run(updatePopupForTab(tabId, changeInfo.url));
        }
        if (tab.active && (changeInfo.status ?? changeInfo.url) !== undefined) {
            run(capture.schedule(tab));
        }
    });

    browser.tabs.onCreated.addListener((tab) => {
        if (tab.id !== undefined) {
            run(updatePopupForTab(tab.id, tab.url));
        }
    });

    browser.tabs.onRemoved.addListener((tabId) => run(Tabs.removeVisit(tabId)));

    browser.runtime.onStartup.addListener(() => run(Effect.all([readMaterial, syncAllPopups], { concurrency: 'unbounded', discard: true })));

    browser.runtime.onExtensionLoaded.addListener(({ reason }) => {
        run(Effect.all([syncMaterial, syncAllPopups, capture.survey({ windowType: 'normal' })], { concurrency: 'unbounded', discard: true }));
        if (reason === 'install') {
            run(
                ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' })).pipe(
                    Effect.when(ExtensionError.call('extension commands', () => browser.commands.getAll(), { _tag: 'Unreadable' }).pipe(Effect.map((commands) => commands.some(({ name = '', shortcut }) => shortcut === '' && Record.has<string, number>(DIRECTIONS, name))))),
                ),
            );
        }
    });

    yield* syncAllPopups;
    return yield* Effect.never;
}).pipe(Effect.provide(Capture.limiterLayer), Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
