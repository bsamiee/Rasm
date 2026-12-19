import iosShare from '@material-symbols/svg-400/outlined/ios_share.svg';
import shareElsewhere from '@material-symbols/svg-400/outlined/share.svg';
import shareWindows from '@material-symbols/svg-400/outlined/share_windows.svg';
import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionEvents } from '@rasm/web-extension/events';
import { Scripting } from '@rasm/web-extension/scripting';
import { Array, Effect, Function } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { showToast } from '#/show-toast?injection';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLYPHS: Partial<Record<chrome.runtime.PlatformInfo['os'], string>> = { [browser.runtime.PlatformOs.MAC]: iosShare, [browser.runtime.PlatformOs.WIN]: shareWindows };
const BADGES = { unreadable: '✕', uncopied: '✕', unconfirmed: '✓' } as const satisfies Partial<Record<keyof typeof messages, string>>;
const SHAREABLE_PROTOCOLS = new Set(['http:', 'https:']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const failed = (reason: keyof typeof BADGES) => (cause: unknown) => ({ reason, cause });

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.gen(function* () {
    yield* Scripting.forwardZoom();
    yield* ExtensionEvents.handle(browser.action.onClicked, ({ id = browser.tabs.TAB_ID_NONE, url }) =>
        Effect.gen(function* () {
            const link = yield* Effect.fromNullishOr(url).pipe(Effect.mapError(failed('unreadable')));
            yield* Effect.tryPromise({ try: () => navigator.clipboard.writeText(link), catch: failed('uncopied') });
            const [{ os }, title] = yield* Effect.tryPromise({ try: () => Promise.all([browser.runtime.getPlatformInfo(), browser.action.getTitle({})]), catch: failed('unconfirmed') });
            const share = SHAREABLE_PROTOCOLS.has(URL.parse(link)?.protocol ?? '') ? { share: { url: link, label: browser.i18n.getMessage('share'), glyph: GLYPHS[os] ?? shareElsewhere } } : {};
            yield* Scripting.inject({ tabId: id }, { kind: 'injection', func: showToast, args: (zoom) => [{ text: browser.i18n.getMessage('copied'), zoom, ...share }] }).pipe(
                Effect.mapError(failed('unconfirmed')),
                Effect.filterOrFail(({ results }) => Array.isReadonlyArrayNonEmpty(results) && results.every(({ result }) => result === true), failed('unconfirmed')),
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
