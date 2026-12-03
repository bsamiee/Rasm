import { Rendition } from '@rasm/media/rendition';
import { Effect } from 'effect';
import { delMany, getMany, keys, set } from 'idb-keyval';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Thumbnails = {
    capture: Effect.fn('Thumbnails.capture')(function* ({ status, windowId }: chrome.tabs.Tab) {
        if (status === 'complete') {
            const [copy, { state }, tabs, pages] = yield* Effect.promise(() =>
                Promise.all([browser.tabs.captureVisibleTab(windowId, { format: 'jpeg', quality: 80 }), browser.windows.get(windowId), browser.tabs.query({}), browser.runtime.getContexts({ contextTypes: [browser.runtime.ContextType.TAB], windowIds: [windowId] })]),
            );
            const tab = tabs.find((open) => open.active && open.windowId === windowId && open.status === 'complete' && state !== 'minimized' && !pages.some(({ tabId }) => tabId === open.id));
            if (tab?.url !== undefined) {
                const { url } = tab;
                const image = yield* Rendition(new Blob([Uint8Array.fromBase64(copy.slice(copy.indexOf(',') + 1))]), { width: 512, type: 'image/webp', quality: 0.8, subject: url });
                yield* Effect.promise(() => set(url, image));
                const stored = yield* Effect.promise(() => keys<string>());
                const closed = new Set(stored).difference(new Set(tabs.map((open) => open.url)));
                yield* Effect.promise(() => delMany([...closed]));
            }
        }
    }),
    of: (urls: readonly string[]) => Effect.promise(() => getMany<Blob | undefined>([...urls])),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Thumbnails };
