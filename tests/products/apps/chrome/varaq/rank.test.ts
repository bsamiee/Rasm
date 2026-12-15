import { assert, it } from '@effect/vitest';
import { Rank } from '@rasm/varaq/rank';
import { Array, Boolean, Number, Order, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SmallInt = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 500 }));
const Timestamp = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 10_000 }));
const WindowId = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 4 }));
const ShortText = Schema.String.check(Schema.isMaxLength(24));
const RECENT_PAIR_ORDER = Order.Tuple([Order.flip(Boolean.Order), Order.flip(Number.Order), Order.flip(Number.Order), Number.Order]);

// --- [MODELS] --------------------------------------------------------------------------

class TabSpec extends Schema.Opaque<TabSpec>()(
    Schema.Struct({
        id: SmallInt,
        windowId: WindowId,
        title: ShortText,
        url: Schema.Literals(['', 'https://alpha.example/docs', 'https://beta.example/mail', 'https://gamma.example/board']),
        pinned: Schema.Boolean,
        audible: Schema.Boolean,
        muted: Schema.Boolean,
        asleep: Schema.Boolean,
        grouped: Schema.Boolean,
        lastAccessed: Timestamp,
        visits: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 5 })),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeTab = (id: number, overrides: Partial<Omit<typeof Rank.Tab.Type, 'id' | 'host' | 'path'>> = {}): typeof Rank.Tab.Type => {
    const url = overrides.url ?? `https://tab-${id}.example/page-${id}`;
    return Rank.Tab.make({
        id,
        windowId: overrides.windowId ?? 1,
        index: overrides.index ?? id,
        title: overrides.title ?? `Tab ${id}`,
        url,
        ...Rank.parseUrl(url),
        pinned: overrides.pinned ?? false,
        audible: overrides.audible ?? false,
        muted: overrides.muted ?? false,
        asleep: overrides.asleep ?? false,
        active: overrides.active ?? false,
        groupId: overrides.groupId ?? Rank.TAB_GROUP_ID_NONE,
        groupTitle: overrides.groupTitle ?? '',
        ...(overrides.groupColor !== undefined && { groupColor: overrides.groupColor }),
        splitViewId: overrides.splitViewId ?? Rank.SPLIT_VIEW_ID_NONE,
        lastAccessed: overrides.lastAccessed ?? id * 100,
    });
};

const makeClosed = (sessionId: string, title: string, url: string, lastModified = 1000): typeof Rank.Closed.Type => Rank.Closed.make({ sessionId, title, url, ...Rank.parseUrl(url), lastModified });

const uniqueById = (specs: readonly TabSpec[]) => Array.dedupeWith(specs, (left, right) => left.id === right.id);

const buildTabs = (specs: readonly TabSpec[]) =>
    uniqueById(specs).map((spec, index) =>
        makeTab(spec.id, { windowId: spec.windowId, index, title: spec.title, url: spec.url, pinned: spec.pinned, audible: spec.audible, muted: spec.muted, asleep: spec.asleep, groupId: spec.grouped ? 7 : Rank.TAB_GROUP_ID_NONE, groupTitle: spec.grouped ? 'Work' : '', lastAccessed: spec.lastAccessed }),
    );

const expectedOpenIds = (tabs: readonly (typeof Rank.Tab.Type)[], hostWindowId: number, predicate: (entry: typeof Rank.Entry.cases.Open.Type) => boolean) =>
    Rank.decorate(tabs, hostWindowId)
        .filter((entry): entry is typeof Rank.Entry.cases.Open.Type => Rank.Entry.guards.Open(entry) && predicate(entry))
        .map(({ tab }) => tab.id)
        .toSorted(Number.Order);

const openSearchIds = (source: { readonly open: readonly (typeof Rank.Tab.Type)[]; readonly closed?: readonly (typeof Rank.Closed.Type)[] | undefined; readonly hostWindowId: number }, input: string) => Rank.search(source, input).flatMap(({ entry }) => (Rank.Entry.guards.Open(entry) ? [entry.tab.id] : []));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { url: 'https://docs.example.com/guide/streams?tab=1#top', expected: { host: 'docs.example.com', path: '/guide/streams?tab=1' } },
    { url: 'chrome://extensions/shortcuts', expected: { host: 'extensions', path: '/shortcuts' } },
    { url: 'about:blank', expected: { host: 'about', path: 'blank' } },
    { url: 'not-a-valid-url', expected: { host: '', path: '' } },
    { url: '', expected: { host: '', path: '' } },
])('parses URL $url into host and path via Rank.parseUrl', ({ url, expected }) => {
    assert.deepStrictEqual(Rank.parseUrl(url), expected);
});

it('orders Rank.recent by hostTabId pinning, visit stamp descending, lastAccessed descending, and id ascending tie-break', () => {
    const tabs = [makeTab(30, { lastAccessed: 500 }), makeTab(10, { lastAccessed: 500 }), makeTab(20, { lastAccessed: 500 }), makeTab(40, { lastAccessed: 900 }), makeTab(50, { lastAccessed: 100 }), makeTab(60, { lastAccessed: 200 })];
    const visits = { '60': 2000, '50': 10 };
    const ordered = Rank.recent(tabs, visits, 50);

    assert.deepStrictEqual(ordered.map(Struct.get('id')), [50, 60, 40, 10, 20, 30]);
});

it('records a visit for each activation in the focused window and each window focus in arrival order, and none for an activation in an unfocused window', () => {
    const ledger = Array.reduce(
        [
            Rank.Change.cases.Activated.make({ tabId: 1, windowId: 10 }),
            Rank.Change.cases.Focused.make({ windowId: 10 }),
            Rank.Change.cases.Activated.make({ tabId: 3, windowId: 20 }),
            Rank.Change.cases.Activated.make({ tabId: 2, windowId: 10 }),
            Rank.Change.cases.Focused.make({ windowId: 20 }),
            Rank.Change.cases.Activated.make({ tabId: 4, windowId: 20 }),
            Rank.Change.cases.Activated.make({ tabId: 6, windowId: 30 }),
            Rank.Change.cases.Activated.make({ tabId: 1, windowId: 10 }),
            Rank.Change.cases.Focused.make({ windowId: 10 }),
            Rank.Change.cases.Replaced.make({ removed: 2, added: 7 }),
        ],
        Rank.Ledger.empty,
        Rank.record,
    );
    const tabs = [makeTab(1), makeTab(4), makeTab(5, { lastAccessed: 900 }), makeTab(6, { lastAccessed: 100 }), makeTab(7)];

    assert.deepStrictEqual(Rank.recent(tabs, ledger.visits, 4).map(Struct.get('id')), [4, 1, 7, 5, 6]);
});

it.prop(
    'satisfies total MRU ordering, hostTabId pinning, id tie-breaking, and permutation determinism in Rank.recent',
    { specs: Schema.Array(TabSpec), hostIndex: SmallInt, shift: SmallInt },
    ({ specs, hostIndex, shift }) => {
        const tabs = buildTabs(specs);
        const visits = Record.fromEntries(uniqueById(specs).flatMap((spec) => (spec.visits > 0 ? [[`${spec.id}`, spec.visits] as const] : [])));
        const hostTabId = Array.match(tabs, { onEmpty: () => -1, onNonEmpty: (present) => present[hostIndex % present.length]?.id ?? -1 });
        const ordered = Rank.recent(tabs, visits, hostTabId);

        assert.strictEqual(ordered.length, tabs.length);
        if (tabs.length > 0) {
            assert.strictEqual(ordered[0]?.id, hostTabId);
        }
        Array.window(ordered, 2).forEach(([left, right]) => {
            const leftKey = [left.id === hostTabId, visits[`${left.id}`] ?? 0, left.lastAccessed, left.id] as const;
            const rightKey = [right.id === hostTabId, visits[`${right.id}`] ?? 0, right.lastAccessed, right.id] as const;
            assert.isTrue(RECENT_PAIR_ORDER(leftKey, rightKey) <= 0);
        });

        const rotated = tabs.length === 0 ? tabs : [...tabs.slice(shift % tabs.length), ...tabs.slice(0, shift % tabs.length)].toReversed();
        assert.deepStrictEqual(Rank.recent(rotated, visits, hostTabId).map(Struct.get('id')), ordered.map(Struct.get('id')));
    },
    { arbitrary: { seed: 42 } },
);

it.prop(
    'computes exact duplicateCount (treating empty URLs as non-duplicates) and otherWindow in Rank.decorate',
    { specs: Schema.Array(TabSpec), hostWindowId: WindowId },
    ({ specs, hostWindowId }) => {
        const tabs = buildTabs(specs);
        const decorated = Rank.decorate(tabs, hostWindowId);

        assert.strictEqual(decorated.length, tabs.length);
        assert.isTrue(decorated.every(Rank.Entry.guards.Open));
        decorated.filter(Rank.Entry.guards.Open).forEach((entry) => {
            assert.strictEqual(entry.duplicateCount, entry.tab.url === '' ? 1 : tabs.filter(({ url }) => url === entry.tab.url).length);
            assert.strictEqual(entry.otherWindow, entry.tab.windowId !== hostWindowId);
            assert.strictEqual(Rank.entryKey(entry), `tab:${entry.tab.id}`);
        });
    },
    { arbitrary: { seed: 107 } },
);

it.prop(
    'enforces all 7 grammar scopes and index/search parity across arbitrary tab pools',
    { specs: Schema.Array(TabSpec), hostWindowId: WindowId },
    ({ specs, hostWindowId }) => {
        const open = buildTabs(specs);
        const closed = [makeClosed('s-1', 'Closed Spec', 'https://closed.example/spec'), makeClosed('s-2', 'Closed Notes', 'https://closed.example/notes')];
        const source = { open, closed, hostWindowId };
        const indexed = Rank.index(source);

        const openScopes = [
            ['/w', (entry: typeof Rank.Entry.cases.Open.Type) => !entry.otherWindow],
            ['/a', ({ tab }: typeof Rank.Entry.cases.Open.Type) => tab.audible || tab.muted],
            ['/p', ({ tab }: typeof Rank.Entry.cases.Open.Type) => tab.pinned],
            ['/g', ({ tab }: typeof Rank.Entry.cases.Open.Type) => tab.groupId !== Rank.TAB_GROUP_ID_NONE],
            ['/dup', ({ duplicateCount }: typeof Rank.Entry.cases.Open.Type) => duplicateCount > 1],
            ['/z', ({ tab }: typeof Rank.Entry.cases.Open.Type) => tab.asleep],
        ] as const;

        openScopes.forEach(([prefix, predicate]) => {
            const fromQuery = Rank.query(indexed, prefix);
            const fromSearch = Rank.search(source, prefix);
            assert.deepStrictEqual(
                fromQuery.map(({ entry }) => Rank.entryKey(entry)),
                fromSearch.map(({ entry }) => Rank.entryKey(entry)),
            );
            const matchedIds = fromQuery.flatMap(({ entry }) => (Rank.Entry.guards.Open(entry) ? [entry.tab.id] : [])).toSorted(Number.Order);
            assert.deepStrictEqual(matchedIds, expectedOpenIds(open, hostWindowId, predicate));
        });

        const intersected = Rank.query(indexed, '/w /p')
            .flatMap(({ entry }) => (Rank.Entry.guards.Open(entry) ? [entry.tab.id] : []))
            .toSorted(Number.Order);
        assert.deepStrictEqual(
            intersected,
            expectedOpenIds(open, hostWindowId, (entry) => !entry.otherWindow && entry.tab.pinned),
        );

        const closedHits = Rank.query(indexed, '/c');
        assert.deepStrictEqual(
            closedHits.map(({ entry }) => Rank.entryKey(entry)),
            ['closed:s-1', 'closed:s-2'],
        );
    },
    { arbitrary: { seed: 314 } },
);

it('matches field aliases (t:, h:, site:, domain:, g:, group:, u:, url:) and folds diacritics', () => {
    const open = [
        makeTab(1, { title: 'Café Espresso Guide', url: 'https://roast.example/beans/light', groupId: 2, groupTitle: 'Brewing' }),
        makeTab(2, { title: 'Streams Reference', url: 'https://docs.effect.website/guides/streams', groupId: 3, groupTitle: 'Engineering' }),
        makeTab(3, { title: 'Quarterly Budget', url: 'https://ledger.internal/2026/q4', groupId: Rank.TAB_GROUP_ID_NONE, groupTitle: '' }),
    ];
    const source = { open, closed: [], hostWindowId: 1 };

    assert.deepStrictEqual(openSearchIds(source, 'cafe'), [1]);
    assert.deepStrictEqual(openSearchIds(source, 't:espresso'), [1]);
    assert.deepStrictEqual(openSearchIds(source, 'h:effect'), [2]);
    assert.deepStrictEqual(openSearchIds(source, 'site:ledger'), [3]);
    assert.deepStrictEqual(openSearchIds(source, 'domain:roast'), [1]);
    assert.deepStrictEqual(openSearchIds(source, 'g:brewing'), [1]);
    assert.deepStrictEqual(openSearchIds(source, 'group:engineering'), [2]);
    assert.deepStrictEqual(openSearchIds(source, 'u:q4'), [3]);
    assert.deepStrictEqual(openSearchIds(source, 'url:streams'), [2]);
});
