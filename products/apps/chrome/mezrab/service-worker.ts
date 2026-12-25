import iosShare from '@material-symbols/svg-400/outlined/ios_share.svg';
import shareElsewhere from '@material-symbols/svg-400/outlined/share.svg';
import shareWindows from '@material-symbols/svg-400/outlined/share_windows.svg';
import { ExtensionError } from '@rasm/web-extension/errors';
import { forwardPageZoom } from '@rasm/web-extension/forward-page-zoom';
import { listen } from '@rasm/web-extension/listen';
import { Array, Effect, Function } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { showToast } from '#/show-toast?injection';

// --- [VALUES] --------------------------------------------------------------------------

const GLYPHS: Partial<Record<chrome.runtime.PlatformInfo['os'], string>> = { [browser.runtime.PlatformOs.MAC]: iosShare, [browser.runtime.PlatformOs.WIN]: shareWindows };
const BADGES = { unreadable: '✕', uncopied: '✕', unconfirmed: '✓' } as const satisfies Partial<Record<keyof typeof messages, string>>;
const SHAREABLE_PROTOCOLS = new Set(['http:', 'https:']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const failed = (reason: keyof typeof BADGES) => (cause: unknown) => ({ reason, cause });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    yield* forwardPageZoom;
    yield* listen(browser.action.onClicked, ({ id = browser.tabs.TAB_ID_NONE, url }) =>
        Effect.gen(function* () {
            const link = yield* Effect.fromNullishOr(url).pipe(Effect.mapError(failed('unreadable')));
            yield* Effect.tryPromise({ try: () => navigator.clipboard.writeText(link), catch: failed('uncopied') });
            const [{ os }, title, zoom] = yield* Effect.tryPromise({ try: () => Promise.all([browser.runtime.getPlatformInfo(), browser.action.getTitle({}), browser.tabs.getZoom(id)]), catch: failed('unconfirmed') });
            const share = SHAREABLE_PROTOCOLS.has(URL.parse(link)?.protocol ?? '') ? { share: { url: link, label: browser.i18n.getMessage('share'), glyph: GLYPHS[os] ?? shareElsewhere } } : {};
            yield* Effect.tryPromise({ try: () => browser.scripting.executeScript({ target: { tabId: id }, injectImmediately: true, func: showToast, args: [{ text: browser.i18n.getMessage('copied'), zoom, ...share }] }), catch: failed('unconfirmed') }).pipe(
                Effect.filterOrFail((results) => Array.isReadonlyArrayNonEmpty(results) && results.every(({ result }) => result === true), failed('unconfirmed')),
            );
            return { text: undefined, title };
        }).pipe(
            Effect.tapError(({ cause }) => Effect.logWarning(cause)),
            Effect.match({ onFailure: ({ reason }) => ({ text: BADGES[reason], title: browser.i18n.getMessage(reason) }), onSuccess: Function.identity }),
            Effect.flatMap(({ text, title }) => ExtensionError.call('action badge and title', () => Promise.all([browser.action.setBadgeText({ tabId: id, text }), browser.action.setTitle({ tabId: id, title })]))),
        ),
    );
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.runFork);
