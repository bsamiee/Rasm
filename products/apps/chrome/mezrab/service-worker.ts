import iosShare from '@material-symbols/svg-400/outlined/ios_share.svg';
import share from '@material-symbols/svg-400/outlined/share.svg';
import shareWindows from '@material-symbols/svg-400/outlined/share_windows.svg';
import { ExtensionAction } from '@rasm/web-extension/action';
import { listen } from '@rasm/web-extension/listen';
import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { ExtensionShortcut } from '@rasm/web-extension/shortcut';
import { Effect } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { showToast } from '#/show-toast?function';

// --- [VALUES] --------------------------------------------------------------------------

const BADGES = { unreadable: '✕', uncopied: '✕', unconfirmed: '✓' } as const satisfies Partial<Record<keyof typeof messages, string>>;
const SHAREABLE_URLS = new URLPattern({ protocol: 'http{s}?' });
const SHARE_ICONS: Partial<Record<chrome.runtime.PlatformInfo['os'], string>> = { [browser.runtime.PlatformOs.MAC]: iosShare, [browser.runtime.PlatformOs.WIN]: shareWindows };

// --- [OPERATIONS] ----------------------------------------------------------------------

const failWith = (reason: keyof typeof BADGES) => (cause: unknown) => ({ cause, action: new ExtensionAction({ badge: BADGES[reason], title: browser.i18n.getMessage(reason) }) });

const copy = ({ id = browser.tabs.TAB_ID_NONE, url, pendingUrl }: chrome.tabs.Tab) =>
    Effect.gen(function* () {
        const link = yield* Effect.fromNullishOr([url, pendingUrl].find(Boolean)).pipe(Effect.mapError(failWith('unreadable')));
        yield* Effect.tryPromise({ try: () => navigator.clipboard.writeText(link), catch: failWith('uncopied') });
        const [{ os }, title, zoom] = yield* Effect.tryPromise({ try: () => Promise.all([browser.runtime.getPlatformInfo(), browser.action.getTitle({}), browser.tabs.getZoom(id)]), catch: failWith('unconfirmed') });
        const shareProps = SHAREABLE_URLS.test(link) ? { share: { url: link, label: browser.i18n.getMessage('share'), icon: SHARE_ICONS[os] ?? share } } : {};
        yield* Effect.tryPromise({ try: () => browser.scripting.executeScript({ target: { tabId: id }, injectImmediately: true, func: showToast, args: [{ text: browser.i18n.getMessage('copied'), zoom, ...shareProps }] }), catch: failWith('unconfirmed') }).pipe(
            Effect.filterOrFail(([frame]) => frame?.result === true, failWith('unconfirmed')),
        );
        return new ExtensionAction({ badge: '', title });
    }).pipe(
        Effect.tapError(({ cause }) => Effect.logWarning(cause)),
        Effect.catch(({ action }) => Effect.succeed(action)),
        Effect.flatMap((action) => action.show(id)),
    );

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    ExtensionOverlay.forwardPageZoom();
    yield* listen(browser.runtime.onInstalled, ({ reason }) => (reason === 'install' ? ExtensionShortcut.openMissing() : Effect.void));
    yield* listen(browser.action.onClicked, copy);
    yield* ExtensionShortcut.onCommand(copy);
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.runFork);
