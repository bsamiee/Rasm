import { ExtensionError } from '@rasm/web-extension/errors';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Effect, FiberMap, Layer, Option, Predicate, Result } from 'effect';
import { RateLimiter } from 'effect/persistence';
import { delMany, get, keys, set } from 'idb-keyval';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = <A>(op: string, fn: () => Promise<A>) => ExtensionError.call(op, fn, { _tag: 'Unreadable' });

const storeThumb = Effect.fnUntraced(function* (url: string, copy: Blob, tabs: readonly chrome.tabs.Tab[]) {
    const { blob } = yield* Encoder.transcode(copy, { width: 448, mime: 'image/webp', quality: 0.8, colorSpace: 'srgb', crop: { aspect: 16 / 10, focus: Rendition.Focus.make({ x: 0.5, y: 0 }) }, subject: url });
    yield* ExtensionError.call('thumbnail cache write', () => set(url, blob));
    const stored = yield* read('thumbnail cache keys', () => keys<string>());
    const live = new Set(Array.filterMap(tabs, ({ url: tabUrl }) => (Predicate.isString(tabUrl) ? Result.succeed(tabUrl) : Result.failVoid)));
    const stale = [...new Set(stored).difference(live)];
    if (Array.isReadonlyArrayNonEmpty(stale)) {
        yield* ExtensionError.call('thumbnail cache prune', () => delMany(stale));
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Capture = {
    make: Effect.gen(function* () {
        const fibers = yield* FiberMap.make<number>();
        const schedule = ({ id, windowId, status }: chrome.tabs.Tab) => {
            if (id === undefined || status !== 'complete') {
                return Effect.void;
            }
            return FiberMap.run(
                fibers,
                id,
                Effect.gen(function* () {
                    yield* RateLimiter.sleep(yield* RateLimiter.RateLimiter, { key: 'capture-visible-tab', limit: browser.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND, window: '1 second', algorithm: 'token-bucket' });
                    const [copy, win, tabs, pages] = yield* read('tab capture', () =>
                        Promise.all([
                            browser.tabs
                                .captureVisibleTab(windowId, { format: 'jpeg', quality: 80 })
                                .then(fetch)
                                .then((r) => r.blob()),
                            browser.windows.get(windowId),
                            browser.tabs.query({}),
                            browser.runtime.getContexts({ contextTypes: [browser.runtime.ContextType.TAB], windowIds: [windowId] }),
                        ]),
                    );
                    const matched = Array.findFirst(tabs, (tab) => tab.active && tab.windowId === windowId && tab.status === 'complete' && win.state !== 'minimized' && !pages.some((p) => p.tabId === tab.id)).pipe(Option.flatMapNullishOr(({ url }) => url));
                    if (Option.isSome(matched)) {
                        yield* storeThumb(matched.value, copy, tabs);
                    }
                }).pipe(Effect.ignoreCause({ log: 'Warn' })),
            ).pipe(Effect.asVoid);
        };
        return {
            schedule,
            survey: (query: chrome.tabs.QueryInfo) => read('active window tabs', () => browser.tabs.query({ ...query, active: true })).pipe(Effect.flatMap(Effect.forEach(schedule, { concurrency: 'unbounded', discard: true }))),
            stream: (urls: readonly string[], send: (url: string, blob: Blob) => Effect.Effect<void, ExtensionError>) =>
                Effect.forEach(Array.dedupe(urls.filter((u) => u.length > 0)), (url) => read('thumbnail read', () => get<Blob>(url)).pipe(Effect.flatMap((blob) => (blob instanceof Blob ? send(url, blob) : Effect.void))), { concurrency: 4, discard: true }),
        } as const;
    }),
    limiterLayer: RateLimiter.layer.pipe(Layer.provide(RateLimiter.layerStoreMemory)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture };
