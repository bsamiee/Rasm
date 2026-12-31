import { SearchMatcher } from '@rasm/search/matcher';
import { ExtensionError } from '@rasm/web-extension/errors';
import { Array, Effect, Number, Option, Order, Schema, Struct } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { Destination } from '#/bar/destination';

// --- [VALUES] --------------------------------------------------------------------------

const LIMITS = { tabs: 6, bookmarks: 4, visits: 5, sites: 6 } as const satisfies Partial<Record<keyof typeof messages, number>>;
const VISIT_ORDER = Order.Tuple([Number.Order, Number.Order, Number.Order]);

// --- [TYPES] ---------------------------------------------------------------------------

const Page = Schema.Struct(Struct.Record(['title', 'url', 'host'], Schema.String));
const OpenTab = Schema.Struct({ ...Page.fields, ...Struct.Record(['tabId', 'windowId'], Schema.Int), lastAccessed: Schema.Finite });
const Sources = Schema.Struct({ tabs: Schema.Array(OpenTab), sites: Schema.Array(Page) });
const Found = Schema.Struct({ bookmarks: Schema.Array(Page), visits: Schema.Array(Page) });
const Row = Schema.Struct({ ...Page.fields, id: Schema.String, group: Schema.optionalKey(Schema.Literals(Struct.keys(LIMITS))), destination: Destination });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

const toPage = ({ title = '', url = '' }: { readonly title?: string | undefined; readonly url?: string | undefined }): typeof Page.Type => {
    const host = URL.parse(url)?.hostname ?? '';
    return { title: [title, host, url].find(Boolean) ?? '', url, host };
};

const collect = <A, B>(subject: string, read: () => Promise<readonly A[]>, project: (items: readonly A[]) => readonly B[]): Effect.Effect<readonly B[]> =>
    ExtensionError.call(subject, read).pipe(
        Effect.map(project),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(Array.empty<B>),
    );

const readSources = (originId: number) =>
    Effect.all(
        {
            tabs: collect(
                'open tabs',
                () => browser.tabs.query({ windowType: 'normal' }),
                (tabs) => tabs.flatMap(({ id, windowId, lastAccessed, title, url, pendingUrl }) => (id === undefined || id === originId ? [] : [{ ...toPage({ title, url: [url, pendingUrl].find(Boolean) }), tabId: id, windowId, lastAccessed }])),
            ),
            sites: collect(
                'frequent sites',
                () => browser.topSites.get(),
                (sites) => sites.map(toPage),
            ),
        },
        { concurrency: 'unbounded' },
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
    const needle = query.toLowerCase();
    const candidates = Destination.read(query);
    const isEmpty = query === '';
    const pagesOf = (group: keyof typeof LIMITS, pages: readonly (typeof Page.Type)[], taken: ReadonlySet<string>) =>
        Array.take(
            Array.dedupeWith(
                pages.filter(({ url }) => url !== '' && !taken.has(url)),
                (left, right) => left.url === right.url,
            ),
            LIMITS[group],
        ).map((page): typeof Row.Type => ({ ...page, id: `${group}:${page.url}`, group, destination: Destination.cases.Address.make({ url: page.url }) }));
    const openTabs = Array.take(isEmpty ? Array.sortWith(tabs, ({ lastAccessed }) => -lastAccessed, Number.Order) : rankTabs(tabs, query).map(Struct.get('item')), LIMITS.tabs).map(({ tabId, windowId, lastAccessed: _, ...page }): typeof Row.Type => ({
        ...page,
        id: `tabs:${tabId}`,
        group: 'tabs',
        destination: Destination.cases.Tab.make({ tabId, windowId }),
    }));
    const tabUrls = new Set(openTabs.map(Struct.get('url')));
    const marked = isEmpty ? [] : pagesOf('bookmarks', bookmarks, tabUrls);
    const visited = isEmpty ? pagesOf('sites', sites, tabUrls) : pagesOf('visits', visits, new Set([...tabUrls, ...marked.map(Struct.get('url'))]));
    const grouped = [...openTabs, ...marked, ...visited];
    const hit = candidates[0]?._tag === 'Search' && needle.length > 1 ? Array.findFirst(grouped, ({ host }) => host.startsWith(needle) || host.replace(/^www\./v, '').startsWith(needle)) : Option.none();
    const typed = candidates.filter((destination) => destination._tag !== 'Address' || !Option.exists(hit, ({ url }) => url === destination.url));
    return [...Option.toArray(Option.map(hit, Struct.omit(['group']))), ...typed.map((destination): typeof Row.Type => ({ ...toPage(destination._tag === 'Address' ? destination : {}), id: destination._tag, destination })), ...grouped.filter((row) => !Option.contains(hit, row))];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Suggestion = Object.assign(Row, { Sources, Found, readSources, find, list });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suggestion };
