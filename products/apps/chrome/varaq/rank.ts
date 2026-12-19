import { Grammar } from '@rasm/search/grammar';
import { Query } from '@rasm/search/query';
import { Array, Boolean, Number, Option, Order, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAB_GROUP_ID_NONE = -1;
const TRAILING_COLON = /:$/v;
const SPLIT_VIEW_ID_NONE = -1;

// --- [MODELS] --------------------------------------------------------------------------

class Tab extends Schema.Opaque<Tab>()(
    Schema.Struct({
        ...Struct.Record(['id', 'windowId', 'index'], Schema.Int),
        ...Struct.Record(['title', 'url', 'host', 'path'], Schema.String),
        ...Struct.Record(['pinned', 'audible', 'muted', 'asleep', 'active'], Schema.Boolean),
        groupId: Schema.Int,
        groupTitle: Schema.String,
        groupColor: Schema.optionalKey(Schema.String),
        splitViewId: Schema.Int,
        lastAccessed: Schema.Finite,
    }),
) {}

class Closed extends Schema.Opaque<Closed>()(Schema.Struct({ ...Struct.Record(['sessionId', 'title', 'url', 'host', 'path'], Schema.String), lastModified: Schema.Finite })) {}

class Replacement extends Schema.Opaque<Replacement>()(Schema.Struct({ removed: Schema.Int, added: Schema.Int })) {}

const Entry = Schema.TaggedUnion({ Open: { tab: Tab, duplicateCount: Schema.Int, otherWindow: Schema.Boolean }, Closed: { closed: Closed } });

class Ledger extends Schema.Opaque<Ledger>()(Schema.Struct({ visits: Schema.Record(Schema.String, Schema.Int), active: Schema.Record(Schema.String, Schema.Int), focused: Schema.optionalKey(Schema.Int) })) {
    static readonly empty: Ledger = { visits: {}, active: {} };
}

const Change = Schema.TaggedUnion({ Activated: Struct.Record(['tabId', 'windowId'], Schema.Int), Focused: Struct.Record(['windowId'], Schema.Int), Removed: Struct.Record(['tabId'], Schema.Int), Replaced: Replacement.fields });

const RECENT_ORDER = Order.Tuple([Order.flip(Boolean.Order), Order.flip(Number.Order), Order.flip(Number.Order), Number.Order]);

const SCOPES = {
    window: { prefixes: ['/w'], matches: ({ otherWindow }) => !otherWindow },
    audio: { prefixes: ['/a'], matches: ({ tab }) => tab.audible || tab.muted },
    pinned: { prefixes: ['/p'], matches: ({ tab }) => tab.pinned },
    grouped: { prefixes: ['/g'], matches: ({ tab }) => tab.groupId !== TAB_GROUP_ID_NONE },
    duplicates: { prefixes: ['/dup'], matches: ({ duplicateCount }) => duplicateCount > 1 },
    asleep: { prefixes: ['/z'], matches: ({ tab }) => tab.asleep },
    closed: { prefixes: ['/c'], matches: () => false },
} satisfies Record<string, { readonly prefixes: readonly string[]; readonly matches: (entry: typeof Entry.cases.Open.Type) => boolean }>;

const FIELDS = {
    title: { aliases: ['t'], value: Entry.match({ Open: ({ tab }) => tab.title, Closed: ({ closed }) => closed.title }), weight: 3 },
    host: { aliases: ['h', 'site', 'domain'], value: Entry.match({ Open: ({ tab }) => tab.host, Closed: ({ closed }) => closed.host }), weight: 2 },
    groupTitle: { aliases: ['g', 'group'], value: Entry.match({ Open: ({ tab }) => tab.groupTitle, Closed: () => '' }), weight: 1.5 },
    path: { aliases: ['u', 'url'], value: Entry.match({ Open: ({ tab }) => tab.path, Closed: ({ closed }) => closed.path }), weight: 1 },
} as const;

const grammar = new Grammar({ scopes: SCOPES, fields: FIELDS });

// --- [OPERATIONS] ----------------------------------------------------------------------

const tabKey = (tabId: number): string => `tab:${tabId}`;

const decorate = (tabs: readonly Tab[], hostWindowId: number): readonly (typeof Entry.Type)[] => {
    const byUrl = Map.groupBy(tabs, Struct.get('url'));
    return tabs.map((tab) => Entry.cases.Open.make({ tab, duplicateCount: tab.url.length === 0 ? 1 : (byUrl.get(tab.url)?.length ?? 1), otherWindow: tab.windowId !== hostWindowId }));
};

const indexPool = (pool: readonly (typeof Entry.Type)[]) => Query.default.fields(pool, { fields: FIELDS, grammar, matchesScope: (item, scope) => (item._tag === 'Closed' ? scope === 'closed' : SCOPES[scope].matches(item)) });

const splitTraits = ['windowId', 'pinned', 'groupId'] as const;
type SplitCandidate = Pick<Tab, (typeof splitTraits)[number]> & { readonly id?: number | undefined; readonly splitViewId?: number | undefined };

const buildIndex = ({ open, closed = [], hostWindowId }: { readonly open: readonly Tab[]; readonly closed?: readonly Closed[] | undefined; readonly hostWindowId: number }) => ({ open: indexPool(decorate(open, hostWindowId)), closed: indexPool(closed.map((entry) => Entry.cases.Closed.make({ closed: entry }))) });

const stamp = (visits: Ledger['visits'], tabId: number): Ledger['visits'] => ({ ...visits, [tabId]: Number.max(0, Number.ReducerMax.combineAll(Record.values(visits))) + 1 });

const query = (index: ReturnType<typeof buildIndex>, input: string) => {
    const parsed = grammar.parse(input);
    return (parsed.scopes.includes('closed') ? index.closed : index.open)(parsed)
        .matches()
        .map(({ item, score, spans }) => ({ entry: item, score, spans }));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rank = {
    Tab,
    Closed,
    Replacement,
    Entry,
    Ledger,
    Change,
    grammar,
    TAB_GROUP_ID_NONE,
    SPLIT_VIEW_ID_NONE,
    canSplit: (host: SplitCandidate, target: SplitCandidate): boolean => host.id !== target.id && host.splitViewId === SPLIT_VIEW_ID_NONE && target.splitViewId === SPLIT_VIEW_ID_NONE && splitTraits.every((key) => host[key] === target[key]),
    parseUrl: (url: string): { readonly host: string; readonly path: string } => Option.match(Option.fromNullishOr(URL.parse(url)), { onNone: () => ({ host: '', path: '' }), onSome: (parsed) => ({ host: parsed.hostname || parsed.protocol.replace(TRAILING_COLON, ''), path: `${parsed.pathname}${parsed.search}` }) }),
    record: (ledger: Ledger, change: typeof Change.Type): Ledger =>
        Change.match(change, {
            Activated: ({ tabId, windowId }) => ({ ...ledger, active: { ...ledger.active, [windowId]: tabId }, visits: windowId === ledger.focused ? stamp(ledger.visits, tabId) : ledger.visits }),
            Focused: ({ windowId }) => ({ ...ledger, focused: windowId, visits: Option.match(Record.get(ledger.active, `${windowId}`), { onNone: () => ledger.visits, onSome: (tabId) => stamp(ledger.visits, tabId) }) }),
            Removed: ({ tabId }) => ({ ...ledger, active: Record.filter(ledger.active, (held) => held !== tabId), visits: Record.remove(ledger.visits, `${tabId}`) }),
            Replaced: ({ removed, added }) => ({ ...ledger, active: Record.map(ledger.active, (held) => (held === removed ? added : held)), visits: Option.match(Record.get(ledger.visits, `${removed}`), { onNone: () => ledger.visits, onSome: (at) => ({ ...Record.remove(ledger.visits, `${removed}`), [added]: at }) }) }),
        }),
    unseen: (ledger: Ledger, change: typeof Change.Type): readonly number[] => Change.matchOrElse(change, { Focused: ({ windowId }) => Array.fromOption(Option.liftPredicate(windowId, (id) => !Record.has(ledger.active, `${id}`))) }, Array.empty<number>),
    recent: (tabs: readonly Tab[], visits: Record.ReadonlyRecord<string, number>, hostTabId: number): readonly Tab[] => Array.sortWith(tabs, (tab) => [tab.id === hostTabId, visits[`${tab.id}`] ?? 0, tab.lastAccessed, tab.id] as const, RECENT_ORDER),
    decorate,
    step: (tabs: readonly Tab[], hostTabId: number, by: number): Option.Option<Tab> =>
        Array.match(tabs, {
            onEmpty: Option.none,
            onNonEmpty: (present) => {
                const count = present.length;
                const offset = by > 0 && Array.headNonEmpty(present).id !== hostTabId ? by - 1 : by;
                return Array.get(present, ((offset % count) + count) % count);
            },
        }),
    index: buildIndex,
    query,
    search: (source: { readonly open: readonly Tab[]; readonly closed?: readonly Closed[] | undefined; readonly hostWindowId: number }, input: string) => query(buildIndex(source), input),
    tabKey,
    entryKey: Entry.match({ Open: ({ tab }) => tabKey(tab.id), Closed: ({ closed }) => `closed:${closed.sessionId}` }),
    successor: (key: string, replaced: readonly Replacement[]): Option.Option<string> => Array.findFirst(replaced, ({ removed }) => tabKey(removed) === key).pipe(Option.map(({ added }) => tabKey(added))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rank };
