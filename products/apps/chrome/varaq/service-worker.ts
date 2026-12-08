import { Rendition } from '@rasm/web-media/rendition';
import { WebExtension } from '@rasm/web-ui/web-extension';
import { Array, Clock, type Data, Effect, Function, Match, Option, Record, SynchronizedRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { delMany, entries, keys, set } from 'idb-keyval';
import { open } from '#/content-script?injection';
import type manifest from '#/manifest.json';
import type { Message } from '#/message';
import { Tabs } from '#/tabs';

// --- [TYPES] ---------------------------------------------------------------------------

type Opened = Data.TaggedEnum.Value<Message, 'Opened'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;

// --- [SERVICES] ------------------------------------------------------------------------

const opening = SynchronizedRef.makeUnsafe(Option.none<Opened>());

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TABS]

const current = Effect.map(
    Effect.promise(() => browser.tabs.query({ active: true, lastFocusedWindow: true, windowType: 'normal' })),
    ([tab]) => tab,
);

const visit = Effect.gen(function* () {
    const visited = yield* current;
    const now = yield* Clock.currentTimeMillis;
    yield* Effect.promise(() => browser.storage.session.set(Record.fromIterableWith(Array.fromNullishOr(visited), ({ id }) => [`${id}`, now])));
});

const go = Effect.fnUntraced(function* (host: number, by: number) {
    const tabs = yield* Tabs.recent(host);
    const target = tabs.at((by > 0 && tabs[0]?.id !== host ? by - 1 : by) % tabs.length);
    if (target !== undefined) {
        yield* Tabs.activate(target);
    }
});

const capture = Effect.fnUntraced(function* ({ status, windowId }: chrome.tabs.Tab) {
    if (status !== 'complete') {
        return;
    }
    const [copy, { state }, tabs, pages] = yield* Effect.promise(() =>
        Promise.all([
            browser.tabs
                .captureVisibleTab(windowId, { format: 'jpeg', quality: 80 })
                .then(fetch)
                .then((response) => response.blob()),
            browser.windows.get(windowId),
            browser.tabs.query({}),
            browser.runtime.getContexts({ contextTypes: [browser.runtime.ContextType.TAB], windowIds: [windowId] }),
        ]),
    );
    const url = tabs.find((tab) => tab.active && tab.windowId === windowId && tab.status === 'complete' && state !== 'minimized' && !pages.some(({ tabId }) => tabId === tab.id))?.url;
    if (url === undefined) {
        return;
    }
    const { blob } = yield* Rendition.decode(copy, url).pipe(
        Effect.flatMap((source) => Rendition.encode(source, { width: 512, mime: 'image/webp', quality: 0.8, subject: url })),
        Effect.scoped,
    );
    yield* Effect.promise(() => set(url, blob));
    const stored = yield* Effect.promise(() => keys<string>());
    yield* Effect.promise(() => delMany([...new Set(stored).difference(new Set(tabs.map((tab) => tab.url)))]));
});

const survey = (windows: chrome.tabs.QueryInfo) =>
    Effect.flatMap(
        Effect.promise(() => browser.tabs.query({ ...windows, active: true })),
        Effect.forEach((tab) => Effect.ignoreCause(capture(tab), { log: 'Warn' }), { concurrency: 'unbounded', discard: true }),
    );

// --- [SESSION]

const close = (host: number, key: string) => Effect.ignoreCause(Effect.promise(() => browser.tabs.sendMessage<Message>(host, { _tag: 'Close', key })));

const release = (key: string) =>
    SynchronizedRef.updateEffect(
        opening,
        Effect.fnUntraced(function* (pending) {
            const ended = Option.filter(pending, (one) => one.key === key);
            if (Option.isNone(ended)) {
                return pending;
            }
            const { host, by } = ended.value;
            yield* current.pipe(
                Effect.flatMap((focused) => Effect.when(go(host, by), Effect.succeed(focused?.id === host))),
                Effect.ignoreCause({ log: 'Warn' }),
            );
            yield* close(host, key);
            return Option.none();
        }),
    );

const run = <A, E>(effect: Effect.Effect<A, E>): void => {
    Effect.runFork(Effect.ignoreCause(effect, { log: 'Warn' }));
};

const pressed = (by: number, held: boolean, tab: chrome.tabs.Tab | undefined): void => {
    if (tab !== undefined) {
        run(capture(tab));
    }
    run(
        opening.pipe(
            SynchronizedRef.modifyEffect(
                Effect.fnUntraced(function* (pending) {
                    const host = tab?.id ?? browser.tabs.TAB_ID_NONE;
                    if (host === browser.tabs.TAB_ID_NONE || URL.parse(tab?.url ?? '')?.protocol === 'view-source:') {
                        return [go(host, by), pending] as const;
                    }
                    if (Option.isSome(pending) && pending.value.host === host) {
                        return [Effect.void, Option.some({ ...pending.value, by: pending.value.by + by })] as const;
                    }
                    const opened: Opened = { _tag: 'Opened', key: SecureRandom.uuidV4Unsafe(), host, by, held };
                    yield* Effect.forkDetach(
                        Effect.promise(() => browser.tabs.getZoom(host)).pipe(
                            Effect.flatMap((zoom) => Effect.promise(() => browser.scripting.executeScript({ target: { tabId: host, allFrames: true }, func: open, args: [opened.key, held, zoom], injectImmediately: true }))),
                            Effect.ignoreCause,
                            Effect.andThen(release(opened.key)),
                        ),
                        { startImmediately: true },
                    );
                    const [stepped, focused] = yield* Effect.all(
                        [
                            Effect.promise(() =>
                                browser.runtime
                                    .sendMessage<Message, unknown>({ _tag: 'Step', by })
                                    .then((answer) => answer === true)
                                    .catch(Function.constFalse),
                            ),
                            current,
                        ],
                        { concurrency: 'unbounded' },
                    );
                    return Match.value({ stepped, moved: focused?.id !== host }).pipe(
                        Match.when({ stepped: true }, () => [close(host, opened.key), pending] as const),
                        Match.when({ moved: true }, () => [Effect.andThen(close(host, opened.key), go(focused?.id ?? browser.tabs.TAB_ID_NONE, by)), pending] as const),
                        Match.orElse(
                            () =>
                                [
                                    pending.pipe(
                                        Option.map((one) => close(one.host, one.key)),
                                        Effect.transposeOption,
                                    ),
                                    Option.some(opened),
                                ] as const,
                        ),
                    );
                }),
            ),
            Effect.flatten,
        ),
    );
};

const arrive = (windowId: number): void => {
    run(survey({ windowId }));
    run(visit);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

browser.commands.onCommand.addListener((command, tab) => {
    Option.match(Record.get<string, number>(DIRECTIONS, command), { onNone: Function.constVoid, onSome: (by) => pressed(by, true, tab) });
});

browser.action.onClicked.addListener((tab) => {
    pressed(DIRECTIONS['cycle-forward'], false, tab);
});

browser.runtime.onMessage.addListener((message: Message, { tab }) => {
    const tabId = tab?.id ?? browser.tabs.TAB_ID_NONE;
    Match.value(message).pipe(
        Match.tags({
            Ready: ({ key }) =>
                run(
                    opening.pipe(
                        SynchronizedRef.modifyEffect((pending) => {
                            const asked = Option.filter(pending, (one) => one.key === key);
                            return asked.pipe(
                                Option.map((opened) => Effect.ignoreCause(Effect.promise(() => browser.runtime.sendMessage<Message>(opened)))),
                                Effect.transposeOption,
                                Effect.as([asked, Option.filter(pending, (one) => one.key !== key)] as const),
                            );
                        }),
                        Effect.flatMap(
                            Option.match({
                                onNone: () => close(tabId, key),
                                onSome: () =>
                                    Effect.flatMap(
                                        Effect.promise(() => entries<string, Blob>()),
                                        (images) => Effect.promise(() => browser.runtime.sendMessage<Message>({ _tag: 'Thumbnails', key, images: new Map(images) })),
                                    ),
                            }),
                        ),
                    ),
                ),
            Released: ({ key }) => run(release(key)),
            Close: ({ key }) => run(close(tabId, key)),
        }),
        Match.orElse(() => undefined),
    );
});

browser.tabs.onActivated.addListener(({ windowId }) => {
    arrive(windowId);
});

browser.windows.onFocusChanged.addListener(
    (windowId) => {
        if (windowId !== browser.windows.WINDOW_ID_NONE) {
            arrive(windowId);
        }
    },
    { windowTypes: ['normal'] },
);

browser.tabs.onUpdated.addListener((_tabId, { status, url }, tab) => {
    if (tab.active && (status ?? url) !== undefined) {
        run(capture(tab));
    }
});

browser.tabs.onZoomChange.addListener(WebExtension.forwardZoom);

browser.tabs.onRemoved.addListener((tabId) => {
    run(Effect.promise(() => browser.storage.session.remove(`${tabId}`)));
});

browser.runtime.onExtensionLoaded.addListener(({ reason }) => {
    run(survey({ windowType: 'normal' }));
    if (reason === 'install') {
        Effect.promise(() => browser.tabs.create({ url: 'chrome://extensions/shortcuts' })).pipe(Effect.when(Effect.promise(() => browser.commands.getAll()).pipe(Effect.map((commands) => commands.some(({ name = '', shortcut }) => shortcut === '' && Record.has<string, number>(DIRECTIONS, name))))), run);
    }
});
