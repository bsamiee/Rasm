import { assert, it } from '@effect/vitest';
import { RecentTabs } from '@rasm/varaq/recent-tabs';
import { SwitcherEntry } from '@rasm/varaq/switcher/entry';
import { Effect, Struct } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const chromeTab = ({ id, url = `https://tab-${id}.test/`, ...fields }: { readonly id: number } & Partial<chrome.tabs.Tab>) => ({ windowId: 1, index: id, title: `Tab ${id}`, pinned: false, discarded: false, frozen: false, active: false, groupId: -1, splitViewId: -1, lastAccessed: -id, id, url, ...fields });

const listOf = (tabs: readonly ReturnType<typeof chromeTab>[], groups: readonly Pick<chrome.tabGroups.TabGroup, 'id' | 'title' | 'color'>[] = [], closed: readonly object[] = []) => {
    vi.stubGlobal('browser', { tabs: { SPLIT_VIEW_ID_NONE: -1, query: () => Promise.resolve(tabs) }, tabGroups: { query: () => Promise.resolve(groups) }, sessions: { getRecentlyClosed: () => Promise.resolve(closed) } });
    return Effect.map(SwitcherEntry.query, (read) => SwitcherEntry.list(read, 1, RecentTabs.of([])));
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { url: 'https://docs.example.com/guide/streams?tab=1#top', expected: { host: 'docs.example.com', path: '/guide/streams?tab=1' } },
    { url: 'chrome://extensions/shortcuts', expected: { host: 'extensions', path: '/shortcuts' } },
    { url: 'file:///Users/reader/notes.html', expected: { host: 'file', path: '/Users/reader/notes.html' } },
    { url: 'about:blank', expected: { host: 'about', path: 'blank' } },
    { url: '', expected: { host: '', path: '' } },
])(
    'splits $url into the host and path a search reads',
    Effect.fnUntraced(function* ({ url, expected }) {
        const { open } = yield* listOf([chromeTab({ id: 1, url })]);

        assert.deepStrictEqual(open.map(Struct.pick(['host', 'path'])), [expected]);
    }),
);

it.effect(
    'counts tabs that share an address, never tabs without one, and marks tabs of another window',
    Effect.fnUntraced(function* () {
        const { open } = yield* listOf([chromeTab({ id: 1, url: 'https://same.test/' }), chromeTab({ id: 2, url: 'https://same.test/', windowId: 2 }), chromeTab({ id: 3, url: '' }), chromeTab({ id: 4, url: '' })]);

        assert.deepStrictEqual(
            open.map(({ tab }) => [tab?.copies, tab?.isInOtherWindow]),
            [
                [2, false],
                [2, true],
                [1, false],
                [1, false],
            ],
        );
    }),
);

it.effect.each([
    { action: 'split', on: 'a tab beside the one it was opened over', entry: {}, calls: [2] },
    { action: 'split', on: 'a tab of another window', entry: { windowId: 2 }, calls: [] },
    { action: 'split', on: 'a pinned tab beside one that is not', entry: { pinned: true }, calls: [] },
    { action: 'discard', on: 'the tab its window shows', entry: { active: true }, calls: [] },
    { action: 'split', on: 'a tab that is split already', entry: { splitViewId: 4 }, calls: [] },
    { action: 'discard', on: 'a tab asleep already', entry: { discarded: true }, calls: [] },
    { action: 'discard', on: 'a tab in the background', entry: {}, calls: [2] },
] as const)(
    'runs $action on $on for tabs $calls',
    Effect.fnUntraced(function* ({ action, entry, calls }) {
        const { open } = yield* listOf([chromeTab({ id: 1 }), chromeTab({ id: 2, ...entry })]);
        const run = vi.fn<(id: number) => Promise<void>>(() => Promise.resolve());
        vi.stubGlobal('browser', { tabs: { move: run, discard: run, createSplit: () => Promise.resolve() } });
        const [host, other] = open;

        yield* Effect.flatMap(Effect.fromNullishOr(other), (tab) => SwitcherEntry.perform(tab, action, host));

        assert.deepEqual(
            run.mock.calls.map(([id]) => id),
            [...calls],
        );
    }),
);

it.effect(
    'lists each tab of a closed window beside tabs closed alone',
    Effect.fnUntraced(function* () {
        const { closed } = yield* listOf(
            [],
            [],
            [
                { lastModified: 2, tab: chromeTab({ id: 1, title: 'Alone', sessionId: '7' }) },
                { lastModified: 1, window: { tabs: [chromeTab({ id: 2, title: 'First', sessionId: '8' }), chromeTab({ id: 3, title: 'Second', sessionId: '9' })] } },
            ],
        );

        assert.deepStrictEqual(closed.map(Struct.pick(['key', 'title'])), [
            { key: '7', title: 'Alone' },
            { key: '8', title: 'First' },
            { key: '9', title: 'Second' },
        ]);
    }),
);

it.effect.each([
    { query: '', expected: ['tab:1', 'tab:2', 'tab:3', 'tab:4', 'tab:5', 'tab:6', 'tab:7', 'tab:8', 'tab:9'] },
    { query: '/w', expected: ['tab:1', 'tab:2', 'tab:3', 'tab:4', 'tab:5', 'tab:6', 'tab:7', 'tab:8'] },
    { query: '/a', expected: ['tab:2', 'tab:3'] },
    { query: '/p', expected: ['tab:4', 'tab:9'] },
    { query: '/g', expected: ['tab:5'] },
    { query: '/dup', expected: ['tab:6', 'tab:7'] },
    { query: '/z', expected: ['tab:8'] },
    { query: '/c', expected: ['s1'] },
    { query: '/w /p', expected: ['tab:4'] },
    { query: '/P', expected: ['tab:4', 'tab:9'] },
])(
    'lists $expected for $query',
    Effect.fnUntraced(function* ({ query, expected }) {
        const list = yield* listOf(
            [
                chromeTab({ id: 1 }),
                chromeTab({ id: 2, mutedInfo: { muted: true } }),
                chromeTab({ id: 3, audible: true }),
                chromeTab({ id: 4, pinned: true }),
                chromeTab({ id: 5, groupId: 9 }),
                chromeTab({ id: 6, url: 'https://same.test/' }),
                chromeTab({ id: 7, url: 'https://same.test/' }),
                chromeTab({ id: 8, discarded: true }),
                chromeTab({ id: 9, windowId: 2, pinned: true }),
            ],
            [{ id: 9, title: 'Work', color: 'blue' }],
            [{ lastModified: 0, tab: chromeTab({ id: 10, sessionId: 's1' }) }],
        );

        assert.deepStrictEqual(
            SwitcherEntry.search(list, query).map(({ item }) => item.key),
            expected,
        );
    }),
);

it.effect.each([
    { query: 'cafe', expected: ['tab:1'] },
    { query: 't:espresso', expected: ['tab:1'] },
    { query: 'h:effect', expected: ['tab:2'] },
    { query: 'site:ledger', expected: ['tab:3'] },
    { query: 'domain:roast', expected: ['tab:1'] },
    { query: 'g:brewing', expected: ['tab:1'] },
    { query: 'group:engineering', expected: ['tab:2'] },
    { query: 'u:q4', expected: ['tab:3'] },
    { query: 'url:streams', expected: ['tab:2'] },
    { query: '-cafe', expected: ['tab:2', 'tab:3'] },
])(
    'finds $expected for $query across titles without their accents, hosts, group titles and paths',
    Effect.fnUntraced(function* ({ query, expected }) {
        const list = yield* listOf(
            [
                chromeTab({ id: 1, title: 'Café Espresso Guide Q4', url: 'https://roast.example/beans/light', groupId: 2 }),
                chromeTab({ id: 2, title: 'Streams Ledger', url: 'https://docs.effect.website/guides/streams', groupId: 3 }),
                chromeTab({ id: 3, title: 'Quarterly Budget', url: 'https://ledger.internal/espresso/q4' }),
            ],
            [
                { id: 2, title: 'Brewing', color: 'red' },
                { id: 3, title: 'Engineering', color: 'blue' },
            ],
        );

        assert.deepStrictEqual(
            SwitcherEntry.search(list, query).map(({ item }) => item.key),
            expected,
        );
    }),
);
