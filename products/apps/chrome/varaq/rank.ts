import { Grammar } from '@rasm/search/grammar';
import { Query } from '@rasm/search/query';
import { Array, Boolean, Number, Option, Order, type Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAB_GROUP_ID_NONE = -1;
const TRAILING_COLON = /:$/v;
const SCOPES = { window: { prefixes: ['/w'] }, audio: { prefixes: ['/a'] }, pinned: { prefixes: ['/p'] }, grouped: { prefixes: ['/g'] }, duplicates: { prefixes: ['/dup'] }, asleep: { prefixes: ['/z'] }, closed: { prefixes: ['/c'] } } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Tab extends Schema.Opaque<Tab>()(
    Schema.Struct({
        id: Schema.Int,
        windowId: Schema.Int,
        index: Schema.Int,
        title: Schema.String,
        url: Schema.String,
        host: Schema.String,
        path: Schema.String,
        pinned: Schema.Boolean,
        audible: Schema.Boolean,
        muted: Schema.Boolean,
        asleep: Schema.Boolean,
        active: Schema.Boolean,
        groupId: Schema.Int,
        groupTitle: Schema.String,
        groupColor: Schema.optionalKey(Schema.String),
        splitViewId: Schema.Int,
        lastAccessed: Schema.Finite,
    }),
) {}

class Closed extends Schema.Opaque<Closed>()(Schema.Struct({ sessionId: Schema.String, title: Schema.String, url: Schema.String, host: Schema.String, path: Schema.String, lastModified: Schema.Finite })) {}

class Replacement extends Schema.Opaque<Replacement>()(Schema.Struct({ removed: Schema.Int, added: Schema.Int })) {}

const Entry = Schema.TaggedUnion({ Open: { tab: Tab, duplicateCount: Schema.Int, otherWindow: Schema.Boolean }, Closed: { closed: Closed } });

const grammar = new Grammar({ scopes: SCOPES, fields: { title: { aliases: ['t'] }, host: { aliases: ['h', 'site', 'domain'] }, groupTitle: { aliases: ['g', 'group'] }, path: { aliases: ['u', 'url'] } } });

const RECENT_ORDER = Order.Tuple([Order.flip(Boolean.Order), Order.flip(Number.Order), Order.flip(Number.Order), Number.Order]);

const SCOPE_PREDICATES = {
    window: ({ otherWindow }: typeof Entry.cases.Open.Type) => !otherWindow,
    audio: ({ tab }: typeof Entry.cases.Open.Type) => tab.audible || tab.muted,
    pinned: ({ tab }: typeof Entry.cases.Open.Type) => tab.pinned,
    grouped: ({ tab }: typeof Entry.cases.Open.Type) => tab.groupId !== TAB_GROUP_ID_NONE,
    duplicates: ({ duplicateCount }: typeof Entry.cases.Open.Type) => duplicateCount > 1,
    asleep: ({ tab }: typeof Entry.cases.Open.Type) => tab.asleep,
    closed: () => false,
} as const satisfies Record<keyof typeof SCOPES, (entry: typeof Entry.cases.Open.Type) => boolean>;

const FIELDS = {
    title: { value: Entry.match({ Open: ({ tab }) => tab.title, Closed: ({ closed }) => closed.title }), weight: 3 },
    host: { value: Entry.match({ Open: ({ tab }) => tab.host, Closed: ({ closed }) => closed.host }), weight: 2 },
    groupTitle: { value: Entry.match({ Open: ({ tab }) => tab.groupTitle, Closed: () => '' }), weight: 1.5 },
    path: { value: Entry.match({ Open: ({ tab }) => tab.path, Closed: ({ closed }) => closed.path }), weight: 1 },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const tabKey = (tabId: number): string => `tab:${tabId}`;

const decorate = (tabs: readonly Tab[], hostWindowId: number): readonly (typeof Entry.Type)[] => {
    const byUrl = Map.groupBy(
        tabs.filter(({ url }) => url.length > 0),
        ({ url }) => url,
    );
    return tabs.map((tab) => Entry.cases.Open.make({ tab, duplicateCount: tab.url.length === 0 ? 1 : (byUrl.get(tab.url)?.length ?? 1), otherWindow: tab.windowId !== hostWindowId }));
};

const indexPool = (pool: readonly (typeof Entry.Type)[]) =>
    Query.default.fields(pool, { fields: FIELDS, prior: (_item, index) => (pool.length - index) * 0.01, grammar, matchesScope: (item, scope: keyof typeof SCOPES) => Entry.match(item, { Closed: () => scope === 'closed', Open: (openEntry) => SCOPE_PREDICATES[scope](openEntry) }) });

const buildIndex = ({ open, closed = [], hostWindowId }: { readonly open: readonly Tab[]; readonly closed?: readonly Closed[] | undefined; readonly hostWindowId: number }) => ({ open: indexPool(decorate(open, hostWindowId)), closed: indexPool(closed.map((entry) => Entry.cases.Closed.make({ closed: entry }))) });

const query = (index: ReturnType<typeof buildIndex>, input: string) => (grammar.parse(input).scopes.includes('closed') ? index.closed : index.open).matches(input).map(({ item, score, spans }) => ({ entry: item, score, spans }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rank = {
    Tab,
    Closed,
    Replacement,
    Entry,
    grammar,
    TAB_GROUP_ID_NONE,
    SPLIT_VIEW_ID_NONE: -1,
    parseUrl: (url: string): { readonly host: string; readonly path: string } => Option.match(Option.fromNullishOr(URL.parse(url)), { onNone: () => ({ host: '', path: '' }), onSome: (parsed) => ({ host: parsed.hostname || parsed.protocol.replace(TRAILING_COLON, ''), path: `${parsed.pathname}${parsed.search}` }) }),
    recent: (tabs: readonly Tab[], visits: Record.ReadonlyRecord<string, number>, hostTabId: number): readonly Tab[] => Array.sortWith(tabs, (tab) => [tab.id === hostTabId, visits[`${tab.id}`] ?? 0, tab.lastAccessed, tab.id] as const, RECENT_ORDER),
    decorate,
    index: buildIndex,
    query,
    search: (source: { readonly open: readonly Tab[]; readonly closed?: readonly Closed[] | undefined; readonly hostWindowId: number }, input: string) => query(buildIndex(source), input),
    tabKey,
    entryKey: Entry.match({ Open: ({ tab }) => tabKey(tab.id), Closed: ({ closed }) => `closed:${closed.sessionId}` }),
    successor: (key: string, replaced: readonly Replacement[]): Option.Option<string> => Array.findFirst(replaced, ({ removed }) => tabKey(removed) === key).pipe(Option.map(({ added }) => tabKey(added))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rank };
