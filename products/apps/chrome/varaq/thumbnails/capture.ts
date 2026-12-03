import { Rendition } from '@rasm/media/rendition';
import { Effect } from 'effect';
import { SwitchError } from '#/error';
import { Thumbnail, Thumbnails } from '#/thumbnails/store';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CAPTURE = { format: 'jpeg', quality: 80 } as const satisfies chrome.extensionTypes.ImageDetails;
const RENDITION = { width: 512, type: 'image/webp', quality: 0.8 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const capture = Effect.fn('capture')(function* (windowId: number) {
    const [copy, [tab], { state }, pages] = yield* Effect.tryPromise({
        try: () => Promise.all([browser.tabs.captureVisibleTab(windowId, CAPTURE), browser.tabs.query({ active: true, windowId }), browser.windows.get(windowId), browser.runtime.getContexts({ contextTypes: [browser.runtime.ContextType.TAB] })]),
        catch: SwitchError.of({ _tag: 'Uncaptured' }, `window ${windowId}`),
    });
    if (tab?.id === undefined || tab.url === undefined || tab.status !== browser.tabs.TabStatus.COMPLETE || state === browser.windows.WindowState.MINIMIZED || pages.some(({ tabId }) => tabId === tab.id)) {
        return;
    }
    const thumbnails = yield* Thumbnails;
    const image = yield* Rendition(new Blob([Uint8Array.fromBase64(copy.slice(copy.indexOf(',') + 1))]), { ...RENDITION, subject: tab.url });
    yield* thumbnails.put(Thumbnail.make({ tabId: tab.id, url: tab.url, image }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { capture };
