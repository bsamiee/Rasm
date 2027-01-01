import { SearchMatcher } from '@rasm/search/matcher';
import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { Array, Effect, Function, Number, Order, Queue, Schema, Stream, Struct } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { Destination } from '#/bar/destination';

// --- [VALUES] --------------------------------------------------------------------------

const OWN = browser.runtime.getURL('');
const LIMITS = { bookmarks: 4, visits: 5, sites: 6 } as const satisfies Partial<Record<keyof typeof messages, number>>;
const VISIT_ORDER = Order.Tuple([Number.Order, Number.Order, Number.Order]);

// --- [TYPES] ---------------------------------------------------------------------------

const Page = Schema.Struct(Struct.Record(['title', 'url', 'host'], Schema.String));
const OpenTab = Schema.Struct({ ...Page.fields, ...Struct.omit(Destination.cases.Tab.fields, ['_tag']), lastAccessed: Schema.Finite });
const Sources = Schema.Struct({ tabs: Schema.Array(OpenTab), sites: Schema.Array(Page) });
const Found = Schema.Struct({ bookmarks: Schema.Array(Page), visits: Schema.Array(Page) });
const Row = Schema.Struct({ ...Page.fields, id: Schema.String, group: Schema.optionalKey(Schema.Literals(['tabs', ...Struct.keys(LIMITS)])), destination: Destination });

// --- [OPERATIONS] ----------------------------------------------------------------------

const toPage = ({ title = '', url = '' }: { readonly title?: string | undefined; readonly url?: string | undefined }): typeof Page.Type => {
    const host = URL.parse(url)?.hostname ?? '';
    return { title: [title, host, url].find(Boolean) ?? '', url, host };
};

// --- [READING]

const collect = <A, B>(subject: string, read: () => Promise<readonly A[]>, project: (items: readonly A[]) => readonly B[]): Effect.Effect<readonly B[]> =>
    ExtensionError.call(subject, read).pipe(
        Effect.map(project),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(Array.empty<B>),
    );

const sources = Stream.unwrap(
    Effect.gen(function* () {
        const removed = yield* Queue.unbounded<number>();
        yield* listen(browser.tabs.onRemoved, (tabId) => Queue.offer(removed, tabId));
        const initial = yield* Effect.all(
            {
                tabs: collect(
                    'open tabs',
                    () => browser.tabs.query({ windowType: 'normal' }),
                    (tabs) => tabs.flatMap(({ id, windowId, lastAccessed, title, url, pendingUrl }) => (id === undefined || id === browser.tabs.TAB_ID_NONE || (pendingUrl ?? url ?? '').startsWith(OWN) ? [] : [{ ...toPage({ title, url: [url, pendingUrl].find(Boolean) }), tabId: id, windowId, lastAccessed }])),
                ),
                sites: collect(
                    'frequent sites',
                    () => browser.topSites.get(),
                    (sites) => sites.map(toPage),
                ),
            },
            { concurrency: 'unbounded' },
        );
        return Stream.scan(Stream.fromQueue(removed), Function.constant(initial), ({ tabs, sites }, id) => ({ tabs: tabs.filter(({ tabId }) => tabId !== id), sites }));
    }),
);

const find = (text: string) =>
    Effect.all(
        {
            bookmarks: collect(
                'bookmarks',
                () => browser.bookmarks.search(text),
                (bookmarks) => bookmarks.map(toPage),
            ),
            visits: collect(
                'history',
                () => browser.history.search({ text, startTime: 0, maxResults: LIMITS.visits * 4 }),
                (visits) => Array.sortWith(visits, ({ typedCount = 0, visitCount = 0, lastVisitTime = 0 }) => [-typedCount, -visitCount, -lastVisitTime] as const, VISIT_ORDER).map(toPage),
            ),
        },
        { concurrency: 'unbounded' },
    );

// --- [LISTING]

const rankTabs = SearchMatcher.default.rank({
    fields: { title: { value: ({ title }: typeof OpenTab.Type) => title, weight: 3 }, host: { value: ({ host }: typeof OpenTab.Type) => host, weight: 2 }, url: { value: ({ url }: typeof OpenTab.Type) => url, initials: false } },
    tieBreaker: ({ lastAccessed }) => lastAccessed,
});

const list = ({ text, sources: { tabs, sites }, found: { bookmarks, visits } }: { readonly text: string; readonly sources: typeof Sources.Type; readonly found: typeof Found.Type }): readonly (typeof Row.Type)[] => {
    const query = text.trim();
    const candidates = Destination.read(query);
    const isEmpty = query === '';
    const pagesOf = (group: keyof typeof LIMITS, pages: readonly (typeof Page.Type)[], taken: ReadonlySet<string>) =>
        Array.take(
            Array.dedupeWith(
                pages.filter(({ url }) => url !== '' && !url.startsWith(OWN) && !taken.has(url)),
                (left, right) => left.url === right.url,
            ),
            LIMITS[group],
        ).map((page): typeof Row.Type => ({ ...page, id: `${group}:${page.url}`, group, destination: Destination.cases.Address.make({ url: page.url }) }));
    const openTabs = (isEmpty ? Array.sortWith(tabs, ({ lastAccessed }) => -lastAccessed, Number.Order) : rankTabs(tabs, query).map(Struct.get('item'))).map(({ tabId, windowId, lastAccessed: _, ...page }): typeof Row.Type => ({
        ...page,
        id: `tabs:${tabId}`,
        group: 'tabs',
        destination: Destination.cases.Tab.make({ tabId, windowId }),
    }));
    const tabUrls = new Set(openTabs.map(Struct.get('url')));
    const marked = isEmpty ? [] : pagesOf('bookmarks', bookmarks, tabUrls);
    const visited = isEmpty ? pagesOf('sites', sites, tabUrls) : pagesOf('visits', visits, new Set([...tabUrls, ...marked.map(Struct.get('url'))]));
    const typed = candidates.map((destination): typeof Row.Type => ({ ...toPage(destination._tag === 'Address' ? destination : {}), id: destination._tag, destination }));
    return [...typed, ...openTabs, ...marked, ...visited];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Suggestion = Object.assign(Row, { Sources, Found, sources, find, list });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suggestion };
