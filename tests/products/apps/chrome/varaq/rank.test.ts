import { assert, it } from '@effect/vitest';
import { Rank } from '@rasm/varaq/rank';
import { Array, Option, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const tab = ({ id, url = `https://tab-${id}.test/`, ...fields }: Pick<typeof Rank.Tab.Type, 'id'> & Partial<typeof Rank.Tab.Type>) =>
    Rank.Tab.make({ windowId: 1, index: id, title: `Tab ${id}`, pinned: false, audible: false, muted: false, asleep: false, active: false, groupId: Rank.TAB_GROUP_ID_NONE, groupTitle: '', splitViewId: Rank.SPLIT_VIEW_ID_NONE, lastAccessed: 0, id, url, ...Rank.parseUrl(url), ...fields });

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [URLS]

it.each([
    { url: 'https://docs.example.com/guide/streams?tab=1#top', expected: { host: 'docs.example.com', path: '/guide/streams?tab=1' } },
    { url: 'chrome://extensions/shortcuts', expected: { host: 'extensions', path: '/shortcuts' } },
    { url: 'file:///Users/reader/notes.html', expected: { host: 'file', path: '/Users/reader/notes.html' } },
    { url: 'about:blank', expected: { host: 'about', path: 'blank' } },
    { url: 'not-a-valid-url', expected: { host: '', path: '' } },
    { url: '', expected: { host: '', path: '' } },
])('splits $url into the host and path a search reads', ({ url, expected }) => {
    assert.deepStrictEqual(Rank.parseUrl(url), expected);
});

// --- [RECENT_ORDER]

it('orders the host tab first, then visited tabs by latest visit, then the rest by latest access, then by id', () => {
    const tabs = [tab({ id: 30, lastAccessed: 500 }), tab({ id: 10, lastAccessed: 500 }), tab({ id: 20, lastAccessed: 500 }), tab({ id: 40, lastAccessed: 900 }), tab({ id: 50, lastAccessed: 100 }), tab({ id: 60, lastAccessed: 200 })];

    assert.deepStrictEqual(Rank.recent(tabs, { 60: 2000, 50: 10 }, 50).map(Struct.get('id')), [50, 60, 40, 10, 20, 30]);
});

it('orders no tab from an empty list', () => {
    assert.deepStrictEqual(Rank.recent([], { 1: 1 }, 1), []);
});

it.prop('orders tabs of distinct ids the same whatever order they arrive in, with the host tab first', { tabs: Schema.NonEmptyArray(Rank.Tab) }, ({ tabs }) => {
    const distinct = Array.dedupeWith(tabs, (one, other) => one.id === other.id);
    const visits = Object.fromEntries(distinct.map(({ id, index }) => [id, index]));
    const host = Array.headNonEmpty(distinct).id;
    const ordered = Rank.recent(distinct, visits, host);

    assert.deepStrictEqual(ordered, Rank.recent(distinct.toReversed(), visits, host));
    assert.strictEqual(ordered[0]?.id, host);
});

// --- [LEDGER]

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
    const tabs = [tab({ id: 1 }), tab({ id: 4 }), tab({ id: 5, lastAccessed: 900 }), tab({ id: 6, lastAccessed: 100 }), tab({ id: 7 })];

    assert.deepStrictEqual(Rank.recent(tabs, ledger.visits, 4).map(Struct.get('id')), [4, 1, 7, 5, 6]);
});

it.each([
    {
        change: 'a replaced active tab, whose successor the next focus of its window stamps',
        changes: [Rank.Change.cases.Focused.make({ windowId: 10 }), Rank.Change.cases.Activated.make({ tabId: 1, windowId: 10 }), Rank.Change.cases.Replaced.make({ removed: 1, added: 2 }), Rank.Change.cases.Focused.make({ windowId: 20 }), Rank.Change.cases.Focused.make({ windowId: 10 })],
        expected: { visits: { 2: 2 }, active: { 10: 2 }, focused: 10 },
    },
    {
        change: 'a removed active tab, whose visit and window entry it drops',
        changes: [Rank.Change.cases.Focused.make({ windowId: 10 }), Rank.Change.cases.Activated.make({ tabId: 1, windowId: 10 }), Rank.Change.cases.Activated.make({ tabId: 2, windowId: 10 }), Rank.Change.cases.Removed.make({ tabId: 2 })],
        expected: { visits: { 1: 1 }, active: {}, focused: 10 },
    },
])('records $change', ({ changes, expected }) => {
    assert.deepStrictEqual(Array.reduce(changes, Rank.Ledger.empty, Rank.record), expected);
});

it.each([
    { held: 'no active tab', ledger: { visits: {}, active: {} }, change: Rank.Change.cases.Focused.make({ windowId: 10 }), expected: [10] },
    { held: 'an active tab', ledger: { visits: {}, active: { 10: 1 } }, change: Rank.Change.cases.Focused.make({ windowId: 10 }), expected: [] },
    { held: 'no active tab', ledger: { visits: {}, active: {} }, change: Rank.Change.cases.Removed.make({ tabId: 1 }), expected: [] },
])('reports the windows to sample when a ledger holding $held for window 10 meets a $change._tag change', ({ ledger, change, expected }) => {
    assert.deepStrictEqual(Rank.unseen(ledger, change), expected);
});

it.each([
    { key: 'tab:2', expected: Option.some('tab:7') },
    { key: 'tab:7', expected: Option.none() },
    { key: 'closed:2', expected: Option.none() },
])('finds the successor of $key among tabs Chrome replaced', ({ key, expected }) => {
    assert.deepStrictEqual(Rank.successor(key, [Rank.Replacement.make({ removed: 2, added: 7 }), Rank.Replacement.make({ removed: 3, added: 8 })]), expected);
});

// --- [SEARCH]

it('counts tabs sharing a URL as duplicates, never a tab with no URL, and marks tabs outside the host window', () => {
    const tabs = [tab({ id: 1, url: 'https://same.test/' }), tab({ id: 2, url: 'https://same.test/', windowId: 2 }), tab({ id: 3, url: '' }), tab({ id: 4, url: '' }), tab({ id: 5 })];

    assert.deepStrictEqual(Rank.decorate(tabs, 1).map(Rank.Entry.match({ Open: ({ duplicateCount, otherWindow }) => [duplicateCount, otherWindow] as const, Closed: () => [0, false] as const })), [
        [2, false],
        [2, true],
        [1, false],
        [1, false],
        [1, false],
    ]);
});

it.each([
    { query: '', expected: ['tab:1', 'tab:2', 'tab:3', 'tab:4', 'tab:5', 'tab:6', 'tab:7', 'tab:8', 'tab:9'] },
    { query: '/w', expected: ['tab:1', 'tab:2', 'tab:3', 'tab:4', 'tab:5', 'tab:6', 'tab:7', 'tab:8'] },
    { query: '/a', expected: ['tab:2', 'tab:3'] },
    { query: '/p', expected: ['tab:4', 'tab:9'] },
    { query: '/g', expected: ['tab:5'] },
    { query: '/dup', expected: ['tab:6', 'tab:7'] },
    { query: '/z', expected: ['tab:8'] },
    { query: '/c', expected: ['closed:s1'] },
    { query: '/w /p', expected: ['tab:4'] },
    { query: '/P', expected: ['tab:4', 'tab:9'] },
])('lists $expected for $query', ({ query, expected }) => {
    const open = [
        tab({ id: 1 }),
        tab({ id: 2, muted: true }),
        tab({ id: 3, audible: true }),
        tab({ id: 4, pinned: true }),
        tab({ id: 5, groupId: 9, groupTitle: 'Work' }),
        tab({ id: 6, url: 'https://same.test/' }),
        tab({ id: 7, url: 'https://same.test/' }),
        tab({ id: 8, asleep: true }),
        tab({ id: 9, windowId: 2, pinned: true }),
    ];
    const closed = [Rank.Closed.make({ sessionId: 's1', title: 'Closed Notes', url: 'https://closed.test/', ...Rank.parseUrl('https://closed.test/'), lastModified: 0 })];

    assert.deepStrictEqual(
        Rank.search({ open, closed, hostWindowId: 1 }, query).map(({ entry }) => Rank.entryKey(entry)),
        expected,
    );
});

it.each([
    { query: 'cafe', expected: [1] },
    { query: 't:espresso', expected: [1] },
    { query: 'h:effect', expected: [2] },
    { query: 'site:ledger', expected: [3] },
    { query: 'domain:roast', expected: [1] },
    { query: 'g:brewing', expected: [1] },
    { query: 'group:engineering', expected: [2] },
    { query: 'u:q4', expected: [3] },
    { query: 'url:streams', expected: [2] },
    { query: '-cafe', expected: [2, 3] },
])('finds tabs $expected for $query across titles folded of diacritics, hosts, group titles, and paths', ({ query, expected }) => {
    const open = [
        tab({ id: 1, title: 'Café Espresso Guide', url: 'https://roast.example/beans/light', groupId: 2, groupTitle: 'Brewing' }),
        tab({ id: 2, title: 'Streams Reference', url: 'https://docs.effect.website/guides/streams', groupId: 3, groupTitle: 'Engineering' }),
        tab({ id: 3, title: 'Quarterly Budget', url: 'https://ledger.internal/2026/q4' }),
    ];

    assert.deepStrictEqual(
        Rank.search({ open, hostWindowId: 1 }, query).map(({ entry }) => Rank.entryKey(entry)),
        expected.map(Rank.tabKey),
    );
});
