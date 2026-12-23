import { Workload } from '@rasm/bench/workload';
import { Rank } from '@rasm/varaq/rank';
import { Array, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const WINDOW = 1;
const HOST_TAB = 1;
const EPOCH = 1_760_000_000_000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const lookUp = (index: ReturnType<typeof Rank.index>) => LOOKUPS.map(({ input }) => Rank.query(index, input).map(({ entry, score, spans }) => ({ key: Rank.entryKey(entry), score, spans })));

const verifyLookups = (found: ReturnType<typeof lookUp>) => assert.deepStrictEqual(found.map(Array.map(Struct.get('key'))), LOOKUPS.map(Struct.get('keys')));

// --- [FIXTURES] ------------------------------------------------------------------------

const VISITS = { 2: 4, 3: 3, 5: 2, 4: 1 };
const RECENT = [HOST_TAB, 2, 3, 5, 4];

const TABS = [
    { title: 'Workspace Home', url: 'https://rasm.dev/workspace', active: true },
    { title: 'Effect Runtime Docs', url: 'https://docs.rs/effect/latest' },
    { title: 'Design System Tokens', url: 'https://design.rasm.dev/tokens', pinned: true },
    { title: 'Systems Podcast Episode 42', url: 'https://audio.example.net/podcast/42', audible: true },
    { title: 'Engineering Metrics Board', url: 'https://metrics.rasm.dev/dashboard', groupId: 11, groupTitle: 'Engineering' },
    { title: 'Release Checklist', url: 'https://ops.rasm.dev/release/v1' },
    { title: 'Release Checklist Mirror', url: 'https://ops.rasm.dev/release/v1' },
    { title: 'Dormant Build Report', url: 'https://ci.rasm.dev/runs/881', asleep: true, windowId: 2 },
];

const CLOSED = [
    { sessionId: 'specification', title: 'Archive Specification Notes', url: 'https://archive.rasm.dev/spec' },
    { sessionId: 'reference', title: 'Legacy Reference Index', url: 'https://legacy.example.org/index' },
].map((session) => Rank.Closed.make({ ...session, ...Rank.parseUrl(session.url), lastModified: EPOCH }));

const LOOKUPS = [
    { input: '/p design', keys: ['tab:3'] },
    { input: '/a podcast', keys: ['tab:4'] },
    { input: '/dup', keys: ['tab:6', 'tab:7'] },
    { input: '/g engineering metrics', keys: ['tab:5'] },
    { input: '/c archive', keys: ['closed:specification'] },
    { input: 'h:docs.rs effect', keys: ['tab:2'] },
    { input: 'design system tokens', keys: ['tab:3'] },
];

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/varaq', () => {
    it('tab order by recency and tab search', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [100, 1000].map((count) => {
                const listed = [...TABS, ...Array.makeBy(count - TABS.length, (index) => ({ title: `Catalog Entry ${index}`, url: `https://catalog-${index % 19}.example.org/item/${index}`, windowId: (index % 2) + 1 }))].map((fields, index) =>
                    Rank.Tab.make({ id: index + 1, index, windowId: WINDOW, pinned: false, audible: false, muted: false, asleep: false, active: false, groupId: Rank.TAB_GROUP_ID_NONE, groupTitle: '', splitViewId: Rank.SPLIT_VIEW_ID_NONE, lastAccessed: EPOCH - index * 1000, ...fields, ...Rank.parseUrl(fields.url) }),
                );
                const source = { open: Rank.recent(listed, VISITS, HOST_TAB), closed: CLOSED, hostWindowId: WINDOW };
                return [count, { count, source, unordered: random.fork(`tabs ${count}`).shuffle(listed), index: Rank.index(source) }] as const;
            }),
            (workload) => [
                workload('Rank.recent tabs', { work: ({ unordered }) => Rank.recent(unordered, VISITS, HOST_TAB).map(Struct.get('id')), verify: (ids, { count }) => assert.deepStrictEqual(ids, [...RECENT, ...Array.range(RECENT.length + 1, count)]) }),
                workload('Rank.index tabs', { work: ({ source }) => Rank.index(source), verify: (index) => verifyLookups(lookUp(index)), digest: lookUp }),
                workload('Rank.query tabs', { work: ({ index }) => lookUp(index), verify: verifyLookups }),
            ],
        );
    });
});
