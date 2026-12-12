import { ExtensionError } from '@rasm/web-extension/errors';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Effect, FiberMap, Layer, Option, UndefinedOr } from 'effect';
import { RateLimiter } from 'effect/persistence';
import { delMany, get, keys, set } from 'idb-keyval';

// --- [CONSTANTS] -----------------------------------------------------------------------

const THUMBNAIL_WIDTH = 448;
const THUMBNAIL_ASPECT = 16 / 10;
const THUMBNAIL_QUALITY = 0.8;

// --- [OPERATIONS] ----------------------------------------------------------------------

const storeThumb = Effect.fnUntraced(function* (url: string, copy: Blob, tabs: readonly chrome.tabs.Tab[]) {
    const { blob } = yield* Encoder.transcode(copy, {
        width: THUMBNAIL_WIDTH,
        mime: 'image/webp',
        quality: THUMBNAIL_QUALITY,
        colorSpace: 'srgb',
        crop: { aspect: THUMBNAIL_ASPECT, focus: Rendition.Focus.make({ x: 0.5, y: 0 }) },
        subject: url,
    });
    yield* ExtensionError.call('thumbnail cache write', () => set(url, blob));
    const stored = yield* ExtensionError.call('thumbnail cache keys', () => keys<string>(), { _tag: 'Unreadable' });
    const live = new Set(Array.getSomes(tabs.map((tab) => Option.fromUndefinedOr(tab.url))));
    const stale = [...new Set(stored).difference(live)];
    if (Array.isReadonlyArrayNonEmpty(stale)) {
        yield* ExtensionError.call('thumbnail cache prune', () => delMany(stale));
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Capture = {
    make: Effect.gen(function* () {
        const fibers = yield* FiberMap.make<number>();
        const schedule = ({ id, windowId, status }: chrome.tabs.Tab) =>
            UndefinedOr.match(id, {
                onUndefined: () => Effect.void,
                onDefined: (tabId) =>
                    status === 'complete'
                        ? FiberMap.run(
                              fibers,
                              tabId,
                              Effect.gen(function* () {
                                  const limiter = yield* RateLimiter.RateLimiter;
                                  yield* RateLimiter.sleep(limiter, {
                                      key: 'capture-visible-tab',
                                      limit: browser.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND,
                                      window: '1 second',
                                      algorithm: 'token-bucket',
                                  });
                                  const [copy, win, tabs, pages] = yield* ExtensionError.call(
                                      'tab capture',
                                      () =>
                                          Promise.all([
                                              browser.tabs
                                                  .captureVisibleTab(windowId, { format: 'jpeg', quality: 80 })
                                                  .then(fetch)
                                                  .then((response) => response.blob()),
                                              browser.windows.get(windowId),
                                              browser.tabs.query({}),
                                              browser.runtime.getContexts({ contextTypes: [browser.runtime.ContextType.TAB], windowIds: [windowId] }),
                                          ]),
                                      { _tag: 'Unreadable' },
                                  );
                                  const matched = Array.findFirst(tabs, (tab) => tab.active && tab.windowId === windowId && tab.status === 'complete' && win.state !== 'minimized' && !pages.some((page) => page.tabId === tab.id)).pipe(Option.flatMapNullishOr(({ url }) => url));
                                  if (Option.isSome(matched)) {
                                      yield* storeThumb(matched.value, copy, tabs);
                                  }
                              }).pipe(Effect.ignoreCause({ log: 'Warn' })),
                          ).pipe(Effect.asVoid)
                        : Effect.void,
            });
        return {
            schedule,
            survey: (query: chrome.tabs.QueryInfo) => ExtensionError.call('active window tabs', () => browser.tabs.query({ ...query, active: true }), { _tag: 'Unreadable' }).pipe(Effect.flatMap(Effect.forEach(schedule, { concurrency: 'unbounded', discard: true }))),
            stream: (urls: readonly string[], send: (url: string, blob: Blob) => Effect.Effect<void, ExtensionError>) =>
                Effect.forEach(Array.dedupe(urls), (url) => ExtensionError.call('thumbnail read', () => get<Blob>(url), { _tag: 'Unreadable' }).pipe(Effect.flatMap((blob) => (blob instanceof Blob ? send(url, blob) : Effect.void))), { concurrency: 4, discard: true }),
        } as const;
    }),
    limiterLayer: RateLimiter.layer.pipe(Layer.provide(RateLimiter.layerStoreMemory)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture };
