import iosShare from '@material-symbols/svg-400/outlined/ios_share.svg';
import shareElsewhere from '@material-symbols/svg-400/outlined/share.svg';
import shareWindows from '@material-symbols/svg-400/outlined/share_windows.svg';
import { Effect, Function } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { toast } from '#/toast?injection';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLYPHS: Partial<Record<chrome.runtime.PlatformInfo['os'], string>> = { [browser.runtime.PlatformOs.MAC]: iosShare, [browser.runtime.PlatformOs.WIN]: shareWindows };

// --- [OPERATIONS] ----------------------------------------------------------------------

const failed = (text: string, title: keyof typeof messages) => (cause: unknown) => ({ text, title: browser.i18n.getMessage(title), cause });

// --- [COMPOSITION] ---------------------------------------------------------------------

browser.tabs.onZoomChange.addListener(({ tabId, newZoomFactor }) => {
    Effect.promise(() => browser.tabs.sendMessage(tabId, newZoomFactor)).pipe(Effect.ignoreCause, Effect.runFork);
});

browser.action.onClicked.addListener(({ id = browser.tabs.TAB_ID_NONE, url }) => {
    Effect.gen(function* () {
        const link = yield* Effect.fromNullishOr(url).pipe(Effect.mapError(failed('✕', 'unreadable')));
        yield* Effect.tryPromise({ try: () => navigator.clipboard.writeText(link), catch: failed('✕', 'uncopied') });
        const [zoom, { os }, title] = yield* Effect.tryPromise({ try: () => Promise.all([browser.tabs.getZoom(id), browser.runtime.getPlatformInfo(), browser.action.getTitle({})]), catch: failed('✓', 'unconfirmed') });
        const share = ['http:', 'https:'].includes(URL.parse(link)?.protocol ?? '') ? { share: { url: link, label: browser.i18n.getMessage('share'), glyph: GLYPHS[os] ?? shareElsewhere } } : {};
        const injected = yield* Effect.tryPromise({ try: () => browser.scripting.executeScript({ target: { tabId: id }, func: toast, args: [{ text: browser.i18n.getMessage('copied'), zoom, ...share }], injectImmediately: true }), catch: failed('✓', 'unconfirmed') });
        return injected.every(({ result }) => result === true) ? { text: undefined, title } : yield* Effect.fail(failed('✓', 'unconfirmed')(injected));
    }).pipe(
        Effect.tapError(({ cause }) => Effect.logWarning(cause)),
        Effect.orElseSucceed(Function.identity),
        Effect.flatMap(({ text, title }) => Effect.promise(() => Promise.all([browser.action.setBadgeText({ tabId: id, text }), browser.action.setTitle({ tabId: id, title })]))),
        Effect.ignoreCause({ log: 'Warn' }),
        Effect.runFork,
    );
});
