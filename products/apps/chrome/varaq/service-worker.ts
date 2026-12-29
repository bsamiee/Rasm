import { Color } from '@rasm/color/color';
import { material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ExtensionAction } from '@rasm/web-extension/action';
import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { openMissingShortcuts } from '@rasm/web-extension/open-missing-shortcuts';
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

const decodeFromFrames = Schema.decodeUnknownOption(Message.FromFrames);

// --- [TYPES] ---------------------------------------------------------------------------

type OpenSwitcher = {
    readonly key: string;
    readonly hostTabId: number;
    readonly delta: number;
    readonly isHeld: boolean;
    readonly isRevealed: boolean;
    readonly closing: Deferred.Deferred<void>;
    readonly toContentScript: (message: typeof Message.ToContentScript.Type) => Effect.Effect<void>;
    readonly toPanel: (message: typeof Message.ToSwitcher.Type) => Effect.Effect<void>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const deriveThemeCss = ({ seed, accent }: Effect.Success<typeof optionColors.get>): string =>
    Result.gen(function* () {
        const scheme = yield* ColorScheme.derive({ tones: { accent }, variant: { _tag: 'Tonal', source: seed } });
        const { fills, hairline, specular } = yield* material(scheme, { backdrops: BACKDROPS });
        const {
            fills: [veil],
        } = yield* material(scheme, { backdrops: BACKDROPS, mixRatios: [0], legible: ['neutral-text', 'muted'] });
        const { canvas, muted } = scheme.colors;
        const colors = {
            ...Struct.pick(scheme.colors, ['accent-tint-pressed', 'muted', 'neutral-text', 'neutral-tint', 'shadow-key', 'surface']),
            ...Record.map({ 'scrim-background': veil, 'scrim-muted': muted, 'scrim-opaque': canvas, 'scrim-text': scheme.colors['neutral-text'] }, Struct.get('dark')),
            'glass-opaque': canvas,
            hairline,
            ring: scheme.colors['accent-text'],
            specular,
        };
        const glass = `linear-gradient(in oklab, ${fills.map((fill) => fill.toCss()).join(', ')})`;
        return `@layer tokens { :root, :host > [popover] { --accent: ${accent}; --glass-fill: ${glass}; ${Record.collect(colors, (name, color) => `--${name}: ${color.toCss()};`).join(' ')} } }`;
    }).pipe(Result.getOrElse(Function.constant('')));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    const [theme, forgetTheme] = yield* cache.get.pipe(
        Effect.flatMap(({ theme: css }) => Effect.fromNullishOr(css)),
        Effect.catch(() =>
            optionColors.get.pipe(
                Effect.map(deriveThemeCss),
                Effect.tap((css) => cache.set({ theme: css })),
            ),
        ),
        Effect.orElseSucceed(Function.constant('')),
        Effect.cachedInvalidateWithTTL(Duration.infinity),
    );
    const deriveTheme = cache.remove().pipe(Effect.andThen(forgetTheme), Effect.andThen(theme));
    const { recent } = yield* RecentTabs.track;
    const currentSwitcher = yield* Ref.make(Option.none<OpenSwitcher>());
    const withKey = (key: string) => Option.filter((switcher: OpenSwitcher) => switcher.key === key);
    const find = (key: string) => Effect.map(Ref.get(currentSwitcher), withKey(key));
    const attach = (key: string, patch: Partial<OpenSwitcher>) =>
        Ref.modify(currentSwitcher, (current) => {
            const attached = current.pipe(
                withKey(key),
                Option.map((switcher) => ({ ...switcher, ...patch })),
            );
            return [attached, Option.orElse(attached, () => current)] as const;
        });
    const previews = yield* openPreviews((tabId) =>
        Effect.map(
            Ref.get(currentSwitcher),
            Option.exists(({ hostTabId }) => hostTabId === tabId),
        ),
    );

    // --- [CLOSING]

    const step = ({ hostTabId, delta }: Pick<OpenSwitcher, 'hostTabId' | 'delta'>) =>
        Effect.all([ExtensionError.call('open tabs', () => browser.tabs.query({ windowType: 'normal' })), recent], { concurrency: 'unbounded' }).pipe(
            Effect.flatMap(([tabs, order]) => Option.match(order.step(tabs, hostTabId, delta), { onNone: () => Effect.void, onSome: (tab) => ExtensionError.call('tab activation', () => RecentTabs.activate(tab)) })),
        );

    const end = ({ key, closing, hostTabId }: OpenSwitcher) => Effect.andThen(Deferred.succeed(closing, undefined), Effect.ignore(ExtensionError.call('release observers', () => browser.tabs.sendMessage(hostTabId, Message.ToFrames.make({ closed: key })))));
    const close = (key: string) =>
        Ref.modify(currentSwitcher, (current) => {
            const closed = withKey(key)(current);
            return [closed, Option.isSome(closed) ? Option.none() : current] as const;
        }).pipe(Effect.tap(Option.match({ onNone: () => Effect.void, onSome: end })));
    const finish = (key: string) => Effect.flatMap(close(key), Option.match({ onNone: () => Effect.void, onSome: step }));

    // --- [OPENING]

    const open = ({ key, hostTabId, delta, isHeld }: OpenSwitcher, windowId: number) =>
        Effect.all([ExtensionError.call('page zoom', () => browser.tabs.getZoom(hostTabId)), theme], { concurrency: 'unbounded' }).pipe(
            Effect.flatMap(([zoom, css]) =>
                ExtensionError.call('panel', () =>
                    browser.scripting.executeScript({ target: { tabId: hostTabId, frameIds: [0] }, injectImmediately: true, func: openPanel, args: [{ key, zoom, css: `${panelCss}\n${css}`, src: browser.runtime.getURL(`${PAGE}#${key}`), title: browser.i18n.getMessage('switcher'), isRevealed: !isHeld }] }),
                ),
            ),
            Effect.matchEffect({
                onFailure: () =>
                    close(key).pipe(
                        Effect.andThen(ExtensionAction.openPopup(PAGE, { id: hostTabId, windowId })),
                        Effect.catch(() => step({ hostTabId, delta })),
                    ),
                onSuccess: ([frame]) =>
                    Option.match(Option.fromNullishOr(frame?.result), {
                        onNone: () => finish(key),
                        onSome: ({ isFocusNested }) => (isFocusNested ? ExtensionError.call('release observers', () => browser.scripting.executeScript({ target: { tabId: hostTabId, allFrames: true }, injectImmediately: true, func: observeModifierRelease, args: [key] })) : Effect.void),
                    }),
            }),
        );

    const release = (key: string) => Effect.flatMap(find(key), Option.match({ onNone: () => Effect.void, onSome: ({ isRevealed, toPanel }) => (isRevealed ? toPanel(Message.ToSwitcher.cases.Released.make({})) : finish(key)) }));

    const press = Effect.fnUntraced(function* (tab: chrome.tabs.Tab, delta: number, isHeld: boolean) {
        const { id = browser.tabs.TAB_ID_NONE, windowId } = tab;
        yield* previews.capture(tab);
        const newSwitcher: OpenSwitcher = { key: SecureRandom.uuidV7Unsafe(), hostTabId: id, delta, isHeld, isRevealed: !isHeld, closing: Deferred.makeUnsafe<void>(), toContentScript: Function.constant(Effect.void), toPanel: Function.constant(Effect.void) };
        const start = open(newSwitcher, windowId);
        yield* Ref.modify(
            currentSwitcher,
            Option.match({
                onNone: () => [start, Option.some(newSwitcher)] as const,
                onSome: (switcher: OpenSwitcher) => (switcher.hostTabId === id ? ([switcher.toPanel(Message.ToSwitcher.cases.Step.make({ delta })), Option.some({ ...switcher, delta: switcher.delta + delta })] as const) : ([Effect.andThen(end(switcher), start), Option.some(newSwitcher)] as const)),
            }),
        ).pipe(Effect.flatten);
    });

    // --- [PORTS]

    const serveContentScript = Effect.fnUntraced(function* (port: chrome.runtime.Port) {
        const { messages, send } = yield* ExtensionPort.open(port, { incoming: Schema.Never, outgoing: Message.ToContentScript });
        yield* attach(port.name, { toContentScript: (message) => Effect.ignoreCause(send(message)) });
        yield* Stream.runDrain(messages);
    });

    const servePanel = Effect.fnUntraced(function* (port: chrome.runtime.Port) {
        const { name } = port;
        const { messages, send } = yield* ExtensionPort.open(port, { incoming: Message.FromSwitcher, outgoing: Message.ToSwitcher });
        const toPanel = (message: typeof Message.ToSwitcher.Type) => Effect.ignoreCause(send(message), { log: 'Warn' });
        const [css, order] = yield* Effect.all([theme, recent], { concurrency: 'unbounded' });
        const { delta, isHeld, toContentScript } = Option.getOrElse(yield* attach(name, { toPanel }), () => ({ delta: 0, isHeld: false, toContentScript: Function.constant(Effect.void) }));
        yield* toPanel(Message.ToSwitcher.cases.Init.make({ css, recent: order, delta, isHeld }));
        yield* messages.pipe(
            Stream.runForEach(
                Message.FromSwitcher.match({
                    Painted: () => Effect.andThen(attach(name, { isRevealed: true }), toContentScript(Message.ToContentScript.cases.Reveal.make({}))),
                    Resize: toContentScript,
                    Closed: () => close(name),
                    Previews: ({ urls }) =>
                        previews.read(urls).pipe(
                            Effect.flatMap((images) => toPanel(Message.ToSwitcher.cases.Previews.make({ previews: images }))),
                            Effect.ignoreCause({ log: 'Warn' }),
                        ),
                }),
            ),
        );
    });

    const serve = Effect.fnUntraced(function* (port: chrome.runtime.Port) {
        const { name, sender } = port;
        const isFramed = (sender?.frameId ?? 0) !== 0;
        yield* Option.match(yield* find(name), { onNone: () => (name === '' && !isFramed ? servePanel(port) : Effect.sync(() => port.disconnect())), onSome: ({ closing }) => (isFramed ? servePanel(port) : serveContentScript(port)).pipe(Effect.raceFirst(Deferred.await(closing)), Effect.ensuring(close(name))) });
    }, Effect.scoped);

    // --- [EVENTS]

    ExtensionOverlay.forwardPageZoom();
    yield* listen(browser.commands.onCommand, (command, tab) => Option.match(Record.get<string, number>(STEPS, command), { onNone: () => Effect.void, onSome: (delta) => (tab === undefined ? step({ hostTabId: browser.tabs.TAB_ID_NONE, delta }) : press(tab, delta, true)) }));
    yield* listen(browser.action.onClicked, (tab) => press(tab, STEPS['cycle-forward'], false));
    yield* listen(browser.runtime.onConnect, serve);
    yield* listen(browser.runtime.onMessage, (message: unknown) => Option.match(decodeFromFrames(message), { onNone: () => Effect.void, onSome: ({ released }) => release(released) }));
    yield* listen(browser.storage.sync.onChanged, () => deriveTheme);
    yield* listen(browser.runtime.onStartup, () => theme);
    yield* listen(browser.runtime.onExtensionLoaded, ({ reason }) => Effect.andThen(deriveTheme, reason === 'install' ? openMissingShortcuts : Effect.void));
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
