import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { ExtensionShortcut } from '@rasm/web-extension/shortcut';
import { Effect, Option } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { openFrame } from '#/bar/open-frame?function';
import { Navigation } from '#/navigation';
import frameCss from '#/bar/open-frame.css?inline';
import themeCss from 'virtual:@rasm/web-ui/theme.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const draw = (tabId: number, src: string) =>
    ExtensionError.call('bar', () => browser.scripting.executeScript({ target: { tabId }, injectImmediately: true, func: openFrame, args: [{ src, title: browser.i18n.getMessage('bar' satisfies keyof typeof messages), css: themeCss + frameCss }] })).pipe(
        Effect.map(([frame]) => frame?.result === true),
        Effect.orElseSucceed(() => false),
    );

const open = Effect.fnUntraced(function* (commandTab: chrome.tabs.Tab | undefined) {
    const current = commandTab ?? (yield* ExtensionError.call('active tab', () => browser.tabs.query({ active: true, lastFocusedWindow: true }))).at(0);
    yield* Navigation.toggle(Navigation.origin(Option.fromUndefinedOr(current)), draw);
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    ExtensionOverlay.forwardPageZoom();
    yield* listen(browser.commands.onCommand, (_, tab) => open(tab));
    yield* listen(browser.runtime.onInstalled, ({ reason }) => (reason === 'install' ? ExtensionShortcut.openMissing(ExtensionError.call('options page', () => browser.runtime.openOptionsPage())) : Effect.void));
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.runFork);
