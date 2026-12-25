import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { DecodedImage } from '@rasm/web-media/ingest/decoded-image';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Effect, FiberHandle, FiberMap, Record, Semaphore } from 'effect';
import { delMany, getMany, keys, set } from 'idb-keyval';

// --- [OPERATIONS] ----------------------------------------------------------------------

const store = Effect.fnUntraced(function* (url: string, image: Blob) {
    const { encode } = yield* DecodedImage.decode(image, url);
    const { blob } = yield* encode({ width: 448, mime: 'image/webp', quality: 0.8, colorSpace: 'srgb', crop: { aspect: 16 / 10, focalPoint: Rendition.FocalPoint.make({ x: 0.5, y: 0 }) } });
    yield* ExtensionError.call('preview write', () => set(url, blob));
}, Effect.scoped);

const photograph = Effect.fnUntraced(function* (tabId: number, windowId: number) {
    const image = yield* Effect.uninterruptible(ExtensionError.call('tab capture', () => browser.tabs.captureVisibleTab(windowId, { format: 'jpeg', quality: 80 }), { _tag: 'Unreadable' }));
    const [tab, { state }] = yield* ExtensionError.call('captured tab', () => Promise.all([browser.tabs.get(tabId), browser.windows.get(windowId)]));
    yield* tab.active && tab.windowId === windowId && tab.status === 'complete' && state !== 'minimized' && tab.url !== undefined ? store(tab.url, new Blob([Uint8Array.fromBase64(image.slice(image.indexOf(',') + 1))], { type: 'image/jpeg' })) : Effect.void;
});

const prune = ExtensionError.call('preview prune', () => Promise.all([keys<string>(), browser.tabs.query({})]).then(([storedUrls, tabs]) => delMany([...new Set(storedUrls).difference(new Set(tabs.map(({ url }) => url)))]))).pipe(Effect.delay('1 second'));

const openPreviews = Effect.fnUntraced(function* (isCovered: (tabId: number) => Effect.Effect<boolean>) {
    const scope = yield* Effect.scope;
    const captures = yield* FiberMap.make<number>();
    const pruning = yield* FiberHandle.make<void, ExtensionError>();
    const quota = yield* Semaphore.make(browser.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND);
    const acquirePermit = (take: Effect.Effect<boolean>) => Effect.acquireRelease(take, (isPermitted) => (isPermitted ? quota.release(1).pipe(Effect.delay('1 second'), Effect.forkIn(scope)) : Effect.void), { interruptible: true });
    const capture = ({ id = browser.tabs.TAB_ID_NONE, windowId, status }: chrome.tabs.Tab, { take, onlyIfMissing }: { readonly take: Effect.Effect<boolean>; readonly onlyIfMissing: boolean }) =>
        status === 'complete'
            ? photograph(id, windowId).pipe(
                  Effect.when(Effect.zipWith(acquirePermit(take), isCovered(id), (isPermitted, isTabCovered) => isPermitted && !isTabCovered)),
                  Effect.scoped,
                  Effect.catchReason('ExtensionError', 'Unreadable', () => Effect.void),
                  Effect.ignoreCause({ log: 'Warn' }),
                  FiberMap.run(captures, id, { onlyIfMissing }),
              )
            : Effect.void;
    const queueOptions = { take: Effect.as(quota.take(1), true), onlyIfMissing: false };
    const captureActive = (query: chrome.tabs.QueryInfo) => ExtensionError.call('active tabs', () => browser.tabs.query({ ...query, active: true })).pipe(Effect.flatMap(Effect.forEach((tab) => capture(tab, queueOptions), { discard: true })));
    const drop = (tabId: number) => Effect.andThen(FiberMap.remove(captures, tabId), FiberHandle.run(pruning, prune));
    yield* listen(browser.tabs.onActivated, ({ windowId }) => captureActive({ windowId }));
    yield* listen(browser.windows.onFocusChanged, (windowId) => (windowId === browser.windows.WINDOW_ID_NONE ? Effect.void : captureActive({ windowId })), { windowTypes: ['normal'] });
    yield* listen(browser.tabs.onUpdated, (tabId, { status, url }, tab) => Effect.andThen(url === undefined ? Effect.void : drop(tabId), tab.active && (status ?? url) !== undefined ? capture(tab, queueOptions) : Effect.void));
    yield* listen(browser.tabs.onRemoved, drop);
    yield* listen(browser.runtime.onExtensionLoaded, () => captureActive({ windowType: 'normal' }));
    return {
        capture: (tab: chrome.tabs.Tab) => capture(tab, { take: quota.takeIfAvailable(1), onlyIfMissing: true }),
        read: (urls: readonly string[]) => ExtensionError.call('previews', () => getMany<Blob | undefined>([...urls])).pipe(Effect.map((previews) => Record.fromEntries(Array.zipWith(urls, previews, (url, preview) => [url, preview ?? null] as const)))),
    } as const;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openPreviews };
