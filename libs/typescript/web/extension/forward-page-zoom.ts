import { Effect } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [OPERATIONS] ----------------------------------------------------------------------

const forwardPageZoom = Effect.suspend(() => listen(browser.tabs.onZoomChange, ({ tabId, newZoomFactor }) => Effect.ignore(ExtensionError.call('page zoom', () => browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor })))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { forwardPageZoom };
