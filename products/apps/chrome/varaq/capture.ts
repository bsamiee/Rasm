import { ExtensionError } from '@rasm/web-extension/errors';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Effect, FiberMap, Option, Predicate, Result, Semaphore, Struct } from 'effect';
import { delMany, get, keys, set } from 'idb-keyval';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = <A>(op: string, fn: () => Promise<A>) => ExtensionError.call(op, fn, { _tag: 'Unreadable' });

const storeThumb = Effect.fnUntraced(function* (url: string, copy: Blob, tabs: readonly chrome.tabs.Tab[]) {
    const { blob } = yield* Encoder.transcode(copy, { width: 448, mime: 'image/webp', quality: 0.8, colorSpace: 'srgb', crop: { aspect: 16 / 10, focus: Rendition.Focus.make({ x: 0.5, y: 0 }) }, subject: url });
    yield* ExtensionError.call('thumbnail cache write', () => set(url, blob));
    const stored = yield* read('thumbnail cache keys', () => keys<string>());
    const live = new Set(Array.filterMap(tabs, ({ url: tabUrl }) => (Predicate.isString(tabUrl) ? Result.succeed(tabUrl) : Result.failVoid)));
    yield* ExtensionError.call('thumbnail cache prune', () => delMany([...new Set(stored).difference(live)]));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Capture = {
    make: Effect.fnUntraced(function* (capturable: (url: string | undefined) => boolean) {
        const scope = yield* Effect.scope;
        const fibers = yield* FiberMap.make<number>();
        const quota = yield* Semaphore.make(browser.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND);
        const schedule = ({ id, windowId, status, url }: chrome.tabs.Tab) =>
            id === undefined || status !== 'complete' || !capturable(url)
                ? Effect.void
                : FiberMap.run(
                      fibers,
                      id,
                      Effect.gen(function* () {
                          const [copy, win, tabs, pages] = yield* Effect.uninterruptibleMask((restore) =>
                              restore(quota.take(1)).pipe(
                                  Effect.andThen(
                                      read('tab capture', () => {
                                          const shot = browser.tabs
                                              .captureVisibleTab(windowId, { format: 'jpeg', quality: 80 })
                                              .then(fetch)
                                              .then((r) => r.blob());
                                          return Promise.all([shot, browser.windows.get(windowId), browser.tabs.query({}), browser.runtime.getContexts({ contextTypes: [browser.runtime.ContextType.TAB], windowIds: [windowId] })]);
                                      }).pipe(Effect.ensuring(quota.release(1).pipe(Effect.delay('1 second'), Effect.forkIn(scope)))),
                                  ),
                              ),
                          );
                          yield* Array.findFirst(tabs, (tab) => tab.active && tab.windowId === windowId && tab.status === 'complete' && win.state !== 'minimized' && !pages.some((p) => p.tabId === tab.id)).pipe(
                              Option.flatMapNullishOr(Struct.get('url')),
                              Option.map((href) => storeThumb(href, copy, tabs)),
                              Effect.transposeOption,
                          );
                      }).pipe(Effect.ignoreCause({ log: 'Warn' })),
                  ).pipe(Effect.asVoid);
        return {
            schedule,
            survey: (query: chrome.tabs.QueryInfo) => read('active window tabs', () => browser.tabs.query({ ...query, active: true })).pipe(Effect.flatMap(Effect.forEach(schedule, { concurrency: 'unbounded', discard: true }))),
            stream: (urls: readonly string[], send: (url: string, blob: Blob) => Effect.Effect<void, ExtensionError>) =>
                Effect.forEach(Array.dedupe(urls.filter((u) => u.length > 0)), (url) => read('thumbnail read', () => get<Blob>(url)).pipe(Effect.flatMap((blob) => (blob instanceof Blob ? send(url, blob) : Effect.void))), { concurrency: 4, discard: true }),
        } as const;
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture };
