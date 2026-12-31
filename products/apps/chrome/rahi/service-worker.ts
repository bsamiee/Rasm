import { ExtensionAction } from '@rasm/web-extension/action';
import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { ExtensionShortcut } from '@rasm/web-extension/shortcut';
import { Effect, Option, Record, UndefinedOr } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { Destination } from '#/bar/destination';
import { openFrame } from '#/bar/open-frame?function';
import type manifest from '#/manifest.json';
import frameCss from '#/bar/open-frame.css?inline';

// --- [VALUES] --------------------------------------------------------------------------

const DISPOSITIONS = { 'open-new-tab': 'foreground', 'open-current-tab': 'current' } as const satisfies Record<keyof typeof manifest.commands, typeof Destination.Disposition.Type>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = (tab: chrome.tabs.Tab | undefined, disposition: typeof Destination.Disposition.Type) => {
    const page = `bar/page.html?${new URLSearchParams({ disposition }).toString()}`;
    const isNewTab = disposition === 'foreground';
    return UndefinedOr.match(tab?.id === undefined ? undefined : { id: tab.id, windowId: tab.windowId, incognito: tab.incognito }, {
        onUndefined: () => (isNewTab ? ExtensionError.call('new tab', () => browser.tabs.create({})) : Effect.void),
        onDefined: (origin) =>
            Effect.firstSuccessOf([
                ExtensionError.call('bar', () => browser.scripting.executeScript({ target: { tabId: origin.id, frameIds: [0] }, injectImmediately: true, func: openFrame, args: [{ css: frameCss, src: browser.runtime.getURL(page), title: browser.i18n.getMessage('bar' satisfies keyof typeof messages) }] })).pipe(
                    Effect.filterOrFail(
                        ([frame]) => frame?.result === true,
                        () => ExtensionError.of({ _tag: 'Unavailable' }, 'bar'),
                    ),
                ),
                ExtensionAction.openPopup(page, origin).pipe(Effect.ensuring(Effect.ignore(new ExtensionAction({ opens: { _tag: 'Click' } }).show(origin.id)))),
                isNewTab ? Destination.open(Destination.cases.Blank.make({}), disposition, origin) : Effect.void,
            ]),
    });
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    ExtensionOverlay.forwardPageZoom();
    yield* listen(browser.commands.onCommand, (command, tab) => Option.match(Record.get<string, typeof Destination.Disposition.Type>(DISPOSITIONS, command), { onNone: () => Effect.void, onSome: (disposition) => open(tab, disposition) }));
    yield* listen(browser.action.onClicked, (tab) => open(tab, DISPOSITIONS['open-new-tab']));
    yield* listen(browser.runtime.onInstalled, ({ reason }) => (reason === 'install' ? ExtensionShortcut.openMissing(ExtensionError.call('options page', () => browser.runtime.openOptionsPage())) : Effect.void));
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.runFork);
