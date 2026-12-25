import iosShare from '@material-symbols/svg-400/outlined/ios_share.svg';
import share from '@material-symbols/svg-400/outlined/share.svg';
import shareWindows from '@material-symbols/svg-400/outlined/share_windows.svg';
import { ExtensionAction } from '@rasm/web-extension/action';
import { listen } from '@rasm/web-extension/listen';
import { openMissingShortcuts } from '@rasm/web-extension/open-missing-shortcuts';
import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Effect, Function } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { showToast } from '#/show-toast?function';

// --- [VALUES] --------------------------------------------------------------------------

const SHARE_ICONS: Partial<Record<chrome.runtime.PlatformInfo['os'], string>> = { [browser.runtime.PlatformOs.MAC]: iosShare, [browser.runtime.PlatformOs.WIN]: shareWindows };
const BADGES = { unreadable: '✕', uncopied: '✕', unconfirmed: '✓' } as const satisfies Partial<Record<keyof typeof messages, string>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const failWith = (reason: keyof typeof BADGES) => (cause: unknown) => ({ reason, cause });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    ExtensionOverlay.forwardPageZoom();
    yield* listen(browser.runtime.onInstalled, ({ reason }) => (reason === 'install' ? openMissingShortcuts : Effect.void));
    yield* listen(browser.action.onClicked, ({ id = browser.tabs.TAB_ID_NONE, url }) =>
        Effect.gen(function* () {
            const link = yield* Effect.fromNullishOr(url).pipe(Effect.mapError(failWith('unreadable')));
            yield* Effect.tryPromise({ try: () => navigator.clipboard.writeText(link), catch: failWith('uncopied') });
            const [{ os }, title, zoom] = yield* Effect.tryPromise({ try: () => Promise.all([browser.runtime.getPlatformInfo(), browser.action.getTitle({}), browser.tabs.getZoom(id)]), catch: failWith('unconfirmed') });
            const shareProps = new URL(link).protocol.startsWith('http') ? { share: { url: link, label: browser.i18n.getMessage('share'), icon: SHARE_ICONS[os] ?? share } } : {};
            yield* Effect.tryPromise({ try: () => browser.scripting.executeScript({ target: { tabId: id }, injectImmediately: true, func: showToast, args: [{ text: browser.i18n.getMessage('copied'), zoom, ...shareProps }] }), catch: failWith('unconfirmed') }).pipe(
                Effect.filterOrFail(([frame]) => frame?.result === true, failWith('unconfirmed')),
            );
            return { badge: '', title };
        }).pipe(
            Effect.tapError(({ cause }) => Effect.logWarning(cause)),
            Effect.match({ onFailure: ({ reason }) => ({ badge: BADGES[reason], title: browser.i18n.getMessage(reason) }), onSuccess: Function.identity }),
            Effect.flatMap((action) => new ExtensionAction(action).show(id)),
        ),
    );
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.runFork);
