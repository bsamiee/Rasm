import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { ExtensionShortcut } from '@rasm/web-extension/shortcut';
import { Effect } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { openFrame } from '#/bar/open-frame?function';
import manifest from '#/manifest.json' with { type: 'json' };
import frameCss from '#/bar/open-frame.css?inline';
import themeCss from 'virtual:@rasm/web-ui/theme.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = Effect.fnUntraced(function* (commandTab: chrome.tabs.Tab | undefined) {
    const tab = commandTab ?? (yield* ExtensionError.call('active tab', () => browser.tabs.query({ active: true, lastFocusedWindow: true }))).at(0);
    const tabId = tab?.id;
    const page = yield* Effect.fromNullishOr(manifest.web_accessible_resources.flatMap(({ resources }) => resources).find((path) => path.endsWith('.html')));
    const frame = { src: browser.runtime.getURL(page), title: browser.i18n.getMessage('bar' satisfies keyof typeof messages), css: themeCss + frameCss };
    yield* tabId === undefined || tabId === browser.tabs.TAB_ID_NONE ? Effect.void : ExtensionError.call('overlay', () => browser.scripting.executeScript({ target: { tabId }, injectImmediately: true, func: openFrame, args: [frame] })).pipe(Effect.ignore({ log: 'Debug' }));
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    ExtensionOverlay.forwardPageZoom();
    yield* listen(browser.commands.onCommand, (_, tab) => open(tab));
    yield* listen(browser.runtime.onInstalled, ({ reason }) => (reason === 'install' ? ExtensionShortcut.openMissing(ExtensionError.call('options page', () => browser.runtime.openOptionsPage())) : Effect.void));
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.runFork);
