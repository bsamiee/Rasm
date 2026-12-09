import { ExtensionError } from '@rasm/web-extension/errors';
import { Array, Effect, Order } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Tabs = {
    recent: (host: number) =>
        Effect.map(
            ExtensionError.call('open tabs', () => Promise.all([browser.tabs.query({ windowType: 'normal' }), browser.storage.session.get<Record<string, number>>()]), { _tag: 'Unreadable' }),
            ([tabs, visits]) => Array.sortWith(tabs, ({ id = host, lastAccessed }) => [id === host, visits[id] ?? 0, lastAccessed] as const, Order.flip(Order.Tuple([Order.Boolean, Order.Number, Order.Number]))),
        ),
    activate: ({ id = browser.tabs.TAB_ID_NONE, windowId }: chrome.tabs.Tab) => ExtensionError.call('tab activation', () => Promise.all([browser.tabs.update(id, { active: true }), browser.windows.update(windowId, { focused: true })])),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tabs };
