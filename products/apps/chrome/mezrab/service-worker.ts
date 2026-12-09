import iosShare from '@material-symbols/svg-400/outlined/ios_share.svg';
import shareElsewhere from '@material-symbols/svg-400/outlined/share.svg';
import shareWindows from '@material-symbols/svg-400/outlined/share_windows.svg';
import { ExtensionError } from '@rasm/web-extension/errors';
import { Zoom } from '@rasm/web-extension/zoom';
import { Effect, Function } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { showToast } from '#/show-toast?injection';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLYPHS: Partial<Record<chrome.runtime.PlatformInfo['os'], string>> = { [browser.runtime.PlatformOs.MAC]: iosShare, [browser.runtime.PlatformOs.WIN]: shareWindows };
const BADGES = { unreadable: '✕', uncopied: '✕', unconfirmed: '✓' } as const satisfies Partial<Record<keyof typeof messages, string>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const failed = (reason: keyof typeof BADGES) => (cause: unknown) => ({ reason, cause });

// --- [COMPOSITION] ---------------------------------------------------------------------

browser.tabs.onZoomChange.addListener(Zoom.forward);

browser.action.onClicked.addListener(({ id = browser.tabs.TAB_ID_NONE, url }) => {
    Effect.gen(function* () {
        const link = yield* Effect.fromNullishOr(url).pipe(Effect.mapError(failed('unreadable')));
        yield* Effect.tryPromise({ try: () => navigator.clipboard.writeText(link), catch: failed('uncopied') });
        const [zoom, { os }, title] = yield* Effect.tryPromise({ try: () => Promise.all([browser.tabs.getZoom(id), browser.runtime.getPlatformInfo(), browser.action.getTitle({})]), catch: failed('unconfirmed') });
        const share = ['http:', 'https:'].includes(URL.parse(link)?.protocol ?? '') ? { share: { url: link, label: browser.i18n.getMessage('share'), glyph: GLYPHS[os] ?? shareElsewhere } } : {};
        yield* Effect.tryPromise({ try: () => browser.scripting.executeScript({ target: { tabId: id }, func: showToast, args: [{ text: browser.i18n.getMessage('copied'), zoom, ...share }], injectImmediately: true }), catch: failed('unconfirmed') }).pipe(
            Effect.filterOrFail((injected) => injected.every(({ result }) => result === true), failed('unconfirmed')),
        );
        return { text: undefined, title };
    }).pipe(
        Effect.tapError(({ cause }) => Effect.logWarning(cause)),
        Effect.match({ onFailure: ({ reason }) => ({ text: BADGES[reason], title: browser.i18n.getMessage(reason) }), onSuccess: Function.identity }),
        Effect.flatMap(({ text, title }) => ExtensionError.call('action badge and title', () => Promise.all([browser.action.setBadgeText({ tabId: id, text }), browser.action.setTitle({ tabId: id, title })]))),
        Effect.ignoreCause({ log: 'Warn' }),
        Effect.runFork,
    );
});
