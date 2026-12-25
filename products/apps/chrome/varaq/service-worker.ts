import { Color } from '@rasm/color/color';
import { material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { ExtensionPort } from '@rasm/web-extension/port';
import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Deferred, Duration, Effect, Function, Option, Record, Ref, Result, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import type manifest from '#/manifest.json';
import { Message } from '#/message';
import { openPreviews } from '#/open-previews';
import { optionColors } from '#/options/colors';
import { observeModifierRelease } from '#/overlay/observe-modifier-release?function';
import { openPanel } from '#/overlay/open-panel?function';
import { RecentTabs } from '#/recent-tabs';
import panelCss from '#/overlay/open-panel.css?inline';

// --- [VALUES] --------------------------------------------------------------------------

const STEPS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;
const PAGE = 'switcher/page.html';
const BACKDROPS = [Color.black, Color.white] as const;

const cache = new ExtensionStorage({ area: 'session', schema: Schema.Struct({ theme: Schema.optionalKey(Schema.String) }) });

const decodeRelease = Schema.decodeUnknownOption(Schema.Struct({ released: Schema.String }));

// --- [TYPES] ---------------------------------------------------------------------------

type OpenSwitcher = {
    readonly key: string;
    readonly hostTabId: number;
    readonly delta: number;
    readonly held: boolean;
    readonly revealed: boolean;
    readonly closed: Deferred.Deferred<void>;
    readonly toContentScript: (message: typeof Message.ToContentScript.Type) => Effect.Effect<void>;
    readonly toPanel: (message: typeof Message.ToSwitcher.Type) => Effect.Effect<void>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const themeCss = ({ seed, accent }: Record<'seed' | 'accent', string>): string =>
    Result.gen(function* () {
        const scheme = yield* ColorScheme.derive({ tones: { accent }, variant: { _tag: 'Tonal', source: seed } });
        const { fills, hairline, specular } = yield* material(scheme, { backdrops: BACKDROPS });
        const {
            fills: [veil],
        } = yield* material(scheme, { backdrops: BACKDROPS, tints: [0], legible: ['neutral-text', 'muted'] });
        const { canvas, 'accent-text': ring, 'neutral-text': text, muted } = scheme.colors;
        const colors = {
            ...Struct.pick(scheme.colors, ['accent-tint-pressed', 'muted', 'neutral-text', 'neutral-tint', 'shadow-key', 'surface']),
            ...Record.map({ 'scrim-background': veil, 'scrim-muted': muted, 'scrim-opaque': canvas, 'scrim-text': text }, Struct.get('dark')),
            'glass-opaque': canvas,
            hairline,
            ring,
            specular,
        };
        const glass = `linear-gradient(in oklab, ${fills.map((fill) => fill.toCss()).join(', ')})`;
        return `@layer tokens { :root, :host > [popover] { --accent: ${accent}; --glass-fill: ${glass}; ${Record.collect(colors, (name, color) => `--${name}: ${color.toCss()};`).join(' ')} } }`;
    }).pipe(Result.getOrElse(Function.constant('')));

const openMissingShortcuts = ExtensionError.call('extension commands', () => browser.commands.getAll()).pipe(
    Effect.flatMap((commands) => (commands.some(({ name = '', shortcut }) => shortcut === '' && Record.has<string, number>(STEPS, name)) ? ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' })) : Effect.void)),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    const [theme, forgetTheme] = yield* cache.get.pipe(
        Effect.flatMap(({ theme: css }) => Effect.fromNullishOr(css)),
        Effect.catch(() =>
            optionColors.get.pipe(
                Effect.map(themeCss),
                Effect.tap((css) => cache.set({ theme: css })),
            ),
        ),
        Effect.orElseSucceed(Function.constant('')),
        Effect.cachedInvalidateWithTTL(Duration.infinity),
    );
    const deriveTheme = cache.remove().pipe(Effect.andThen(forgetTheme), Effect.andThen(theme));
    const { recent } = yield* RecentTabs.track;
    const opened = yield* Ref.make(Option.none<OpenSwitcher>());
    const find = (key: string) =>
        Effect.map(
            Ref.get(opened),
            Option.filter((switcher) => switcher.key === key),
        );
    const attach = (key: string, patch: Partial<OpenSwitcher>) =>
        Effect.map(
            Ref.updateAndGet(
                opened,
                Option.map((switcher) => (switcher.key === key ? { ...switcher, ...patch } : switcher)),
            ),
            Option.filter((switcher) => switcher.key === key),
        );
    const previews = yield* openPreviews((tabId) =>
        Effect.map(
            Ref.get(opened),
            Option.exists(({ hostTabId }) => hostTabId === tabId),
        ),
    );

    // --- [CLOSING]

    const step = ({ hostTabId, delta }: Pick<OpenSwitcher, 'hostTabId' | 'delta'>) =>
        Effect.all([ExtensionError.call('open tabs', () => browser.tabs.query({ windowType: 'normal' })), recent], { concurrency: 'unbounded' }).pipe(
            Effect.flatMap(([tabs, order]) => Option.match(order.step(tabs, hostTabId, delta), { onNone: () => Effect.void, onSome: (tab) => ExtensionError.call('tab activation', () => RecentTabs.activate(tab)) })),
        );

    const end = ({ key, closed, hostTabId }: OpenSwitcher) => Effect.andThen(Deferred.succeed(closed, undefined), Effect.ignore(ExtensionError.call('release observers', () => browser.tabs.sendMessage(hostTabId, { closed: key }))));
    const close = (key: string) => Ref.modify(opened, (current) => (Option.exists(current, (switcher) => switcher.key === key) ? [current, Option.none()] : [Option.none(), current])).pipe(Effect.tap(Option.match({ onNone: () => Effect.void, onSome: end })));
    const finish = (key: string) => Effect.flatMap(close(key), Option.match({ onNone: () => Effect.void, onSome: step }));

    // --- [OPENING]

    const openPopup = (tabId: number, windowId: number) =>
        Effect.andThen(
            ExtensionError.call('popup page', () => browser.action.setPopup({ tabId, popup: PAGE })),
            ExtensionError.call('popup', () => browser.action.openPopup({ windowId })),
        );

    const open = ({ key, hostTabId, delta, held }: OpenSwitcher, windowId: number) =>
        Effect.all([ExtensionError.call('page zoom', () => browser.tabs.getZoom(hostTabId)), theme], { concurrency: 'unbounded' }).pipe(
            Effect.flatMap(([zoom, css]) =>
                ExtensionError.call('panel', () =>
                    browser.scripting.executeScript({ target: { tabId: hostTabId, frameIds: [0] }, injectImmediately: true, func: openPanel, args: [{ key, zoom, css: `${panelCss}\n${css}`, src: browser.runtime.getURL(`${PAGE}#${key}`), title: browser.i18n.getMessage('switcher'), revealed: !held }] }),
                ),
            ),
            Effect.matchEffect({
                onFailure: () =>
                    close(key).pipe(
                        Effect.andThen(openPopup(hostTabId, windowId)),
                        Effect.catch(() => step({ hostTabId, delta })),
                    ),
                onSuccess: ([frame]) =>
                    Option.match(Option.fromNullishOr(frame?.result), {
                        onNone: () => finish(key),
                        onSome: ({ framed }) => (framed ? ExtensionError.call('release observers', () => browser.scripting.executeScript({ target: { tabId: hostTabId, allFrames: true }, injectImmediately: true, func: observeModifierRelease, args: [key] })) : Effect.void),
                    }),
            }),
        );

    const release = (key: string) => Effect.flatMap(find(key), Option.match({ onNone: () => Effect.void, onSome: ({ revealed, toPanel }) => (revealed ? toPanel(Message.ToSwitcher.cases.Released.make({})) : finish(key)) }));

    const press = Effect.fnUntraced(function* (tab: chrome.tabs.Tab, delta: number, held: boolean) {
        const { id = browser.tabs.TAB_ID_NONE, windowId } = tab;
        yield* previews.capture(tab);
        const fresh: OpenSwitcher = { key: SecureRandom.uuidV7Unsafe(), hostTabId: id, delta, held, revealed: !held, closed: Deferred.makeUnsafe<void>(), toContentScript: Function.constant(Effect.void), toPanel: Function.constant(Effect.void) };
        const shown = yield* Ref.getAndUpdate(opened, (current) => Option.some(Option.match(current, { onNone: () => fresh, onSome: (switcher) => (switcher.hostTabId === id ? { ...switcher, delta: switcher.delta + delta } : fresh) })));
        yield* Option.match(shown, { onNone: () => open(fresh, windowId), onSome: (switcher) => (switcher.hostTabId === id ? switcher.toPanel(Message.ToSwitcher.cases.Step.make({ delta })) : Effect.andThen(end(switcher), open(fresh, windowId))) });
    });

    // --- [PORTS]

    const serveContentScript = Effect.fnUntraced(function* (connected: chrome.runtime.Port) {
        const { messages, send } = yield* ExtensionPort.open(connected, { incoming: Schema.Never, outgoing: Message.ToContentScript });
        yield* attach(connected.name, { toContentScript: (message) => Effect.ignoreCause(send(message)) });
        yield* Stream.runDrain(messages);
    });

    const servePanel = Effect.fnUntraced(function* (connected: chrome.runtime.Port) {
        const { name } = connected;
        const { messages, send } = yield* ExtensionPort.open(connected, { incoming: Message.FromSwitcher, outgoing: Message.ToSwitcher });
        const toPanel = (message: typeof Message.ToSwitcher.Type) => Effect.ignoreCause(send(message), { log: 'Warn' });
        const [css, order] = yield* Effect.all([theme, recent], { concurrency: 'unbounded' });
        const { delta, held, toContentScript } = Option.getOrElse(yield* attach(name, { toPanel }), () => ({ delta: 0, held: false, toContentScript: Function.constant(Effect.void) }));
        yield* toPanel(Message.ToSwitcher.cases.Init.make({ css, recent: order, delta, held }));
        yield* messages.pipe(
            Stream.runForEach(
                Message.FromSwitcher.match({
                    Painted: () => Effect.andThen(attach(name, { revealed: true }), toContentScript(Message.ToContentScript.cases.Reveal.make({}))),
                    Resize: toContentScript,
                    Closed: () => close(name),
                    Previews: ({ urls }) =>
                        previews.read(urls).pipe(
                            Effect.flatMap((stored) => toPanel(Message.ToSwitcher.cases.Previews.make({ previews: stored }))),
                            Effect.ignoreCause({ log: 'Warn' }),
                        ),
                }),
            ),
        );
    });

    const serve = Effect.fnUntraced(function* (connected: chrome.runtime.Port) {
        const { name, sender } = connected;
        const framed = (sender?.frameId ?? 0) !== 0;
        yield* Option.match(yield* find(name), {
            onNone: () => (name === '' && !framed ? servePanel(connected) : Effect.sync(() => connected.disconnect())),
            onSome: ({ closed }) => (framed ? servePanel(connected) : serveContentScript(connected)).pipe(Effect.raceFirst(Deferred.await(closed)), Effect.ensuring(close(name))),
        });
    }, Effect.scoped);

    // --- [EVENTS]

    ExtensionOverlay.forwardPageZoom();
    yield* listen(browser.commands.onCommand, (command, tab) => Option.match(Record.get<string, number>(STEPS, command), { onNone: () => Effect.void, onSome: (delta) => (tab === undefined ? step({ hostTabId: browser.tabs.TAB_ID_NONE, delta }) : press(tab, delta, true)) }));
    yield* listen(browser.action.onClicked, (tab) => press(tab, STEPS['cycle-forward'], false));
    yield* listen(browser.runtime.onConnect, serve);
    yield* listen(browser.runtime.onMessage, (message: unknown) => Option.match(decodeRelease(message), { onNone: () => Effect.void, onSome: ({ released }) => release(released) }));
    yield* listen(browser.storage.sync.onChanged, () => deriveTheme);
    yield* listen(browser.runtime.onStartup, () => theme);
    yield* listen(browser.runtime.onExtensionLoaded, ({ reason }) => Effect.andThen(deriveTheme, reason === 'install' ? openMissingShortcuts : Effect.void));
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
