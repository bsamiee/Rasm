import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Rank } from '@rasm/varaq/rank';
import { Array, Boolean, Number, Order, type Record, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Tab = typeof Rank.Tab.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 1000);

const HOST_WINDOW_ID = 1;

const HOST_TAB_ID = 1;

const BASE_TIMESTAMP = 1_760_000_000_000;

const RECENT_ORDER = Order.Tuple([Order.flip(Boolean.Order), Order.flip(Number.Order), Order.flip(Number.Order), Number.Order]);

const VISITS: Record.ReadonlyRecord<string, number> = { '2': BASE_TIMESTAMP + 50_000, '3': BASE_TIMESTAMP + 40_000, '5': BASE_TIMESTAMP + 30_000, '4': BASE_TIMESTAMP + 20_000 };

const TAB_DEFAULTS = { windowId: HOST_WINDOW_ID, pinned: false, audible: false, muted: false, asleep: false, active: false, groupId: Rank.TAB_GROUP_ID_NONE, groupTitle: '', splitViewId: Rank.SPLIT_VIEW_ID_NONE };

const LOOKUPS = [
    { input: '/p design', expected: ['tab:3'] },
    { input: '/a podcast', expected: ['tab:4'] },
    { input: '/dup', expected: ['tab:6', 'tab:7'] },
    { input: '/g engineering metrics', expected: ['tab:5'] },
    { input: '/c archive', expected: ['closed:closed-1'] },
    { input: 'h:docs.rs effect', expected: ['tab:2'] },
    { input: 'design system tokens', expected: ['tab:3'] },
];

// --- [OPERATIONS] ----------------------------------------------------------------------

const tab = (fields: Pick<Tab, 'id' | 'index' | 'title' | 'url' | 'lastAccessed'> & Partial<Omit<Tab, 'host' | 'path'>>) => Rank.Tab.make({ ...TAB_DEFAULTS, ...fields, ...Rank.parseUrl(fields.url) });


const recency = (entry: Tab) => [entry.id === HOST_TAB_ID, VISITS[`${entry.id}`] ?? 0, entry.lastAccessed, entry.id] as const;

const scored = (results: readonly ReturnType<typeof Rank.query>[]) => Array.map(results, (hits) => Array.map(hits, ({ entry, score }) => [Rank.entryKey(entry), score] as const));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/varaq', () => {
    it('Rank.recent and Rank.search over tab records', async ({ bench }) => {
        const featured = [
            tab({ id: HOST_TAB_ID, index: 0, title: 'Rasm Command Center', url: 'https://rasm.dev/workspace', active: true, lastAccessed: BASE_TIMESTAMP - 5000 }),
            tab({ id: 2, index: 1, title: 'Effect Runtime Docs', url: 'https://docs.rs/effect/latest', lastAccessed: BASE_TIMESTAMP + 9000 }),
            tab({ id: 3, index: 2, title: 'Design System Tokens', url: 'https://design.rasm.dev/tokens', pinned: true, lastAccessed: BASE_TIMESTAMP + 8000 }),
            tab({ id: 4, index: 3, title: 'Systems Podcast Episode 42', url: 'https://audio.example.net/podcast/42', audible: true, lastAccessed: BASE_TIMESTAMP + 7000 }),
            tab({ id: 5, index: 4, title: 'Engineering Metrics Board', url: 'https://metrics.rasm.dev/dashboard', groupId: 11, groupTitle: 'Engineering', lastAccessed: BASE_TIMESTAMP + 6000 }),
            tab({ id: 6, index: 5, title: 'Release Checklist', url: 'https://ops.rasm.dev/release/v1', splitViewId: 4, lastAccessed: BASE_TIMESTAMP + 5000 }),
            tab({ id: 7, index: 6, title: 'Release Checklist Mirror', url: 'https://ops.rasm.dev/release/v1', splitViewId: 4, lastAccessed: BASE_TIMESTAMP + 4000 }),
            tab({ id: 8, index: 7, title: 'Dormant Build Report', url: 'https://ci.rasm.dev/runs/881', asleep: true, windowId: 2, lastAccessed: BASE_TIMESTAMP + 3000 }),
        ];
        const history = Array.map(
            [
                { sessionId: 'closed-1', title: 'Archive Specification Notes', url: 'https://archive.rasm.dev/spec', lastModified: BASE_TIMESTAMP + 2000 },
                { sessionId: 'closed-2', title: 'Legacy Reference Index', url: 'https://legacy.example.org/index', lastModified: BASE_TIMESTAMP + 1000 },
            ],
            (entry) => Rank.Closed.make({ ...entry, ...Rank.parseUrl(entry.url) }),
        );
        const validate = (results: readonly ReturnType<typeof Rank.query>[]) =>
            assert.deepStrictEqual<unknown>(
                Array.map(results, (hits) => Array.map(hits, ({ entry }) => Rank.entryKey(entry))),
                Array.map(LOOKUPS, Struct.get('expected')),
            );
        const rows = Array.map(SIZES, (count) => {
            const open = [
                ...Array.makeBy(count - featured.length, (offset) =>
                    tab({
                        id: featured.length + offset + 1,
                        windowId: (offset % 2) + 1,
                        index: featured.length + offset,
                        title: `Catalog Entry ${20_000 + offset}`,
                        url: `https://catalog-${offset % 19}.example.org/item/${featured.length + offset + 1}`,
                        lastAccessed: BASE_TIMESTAMP - (offset + 10) * 1000,
                    }),
                ).toReversed(),
                ...featured.toReversed(),
            ];
            const source = { open: Rank.recent(open, VISITS, HOST_TAB_ID), closed: history, hostWindowId: HOST_WINDOW_ID };
            const index = Rank.index(source);
            return [
                BenchmarkCase.sync(bench, `rank.recent ${count} tabs`, {
                    work: () => Rank.recent(open, VISITS, HOST_TAB_ID),
                    validate: (sorted) => {
                        assert.strictEqual(sorted.length, count);
                        assert.deepStrictEqual(Array.map(Array.take(sorted, 5), Struct.get('id')), [HOST_TAB_ID, 2, 3, 5, 4]);
                        assert.isTrue(Array.window(sorted, 2).every(([left, right]) => RECENT_ORDER(recency(left), recency(right)) <= 0));
                    },
                    fingerprint: (sorted) => Array.map(sorted, Struct.get('id')),
                }),
                BenchmarkCase.sync(bench, `rank.search ${count} tabs`, { work: () => Array.map(LOOKUPS, ({ input }) => Rank.search(source, input)), validate, fingerprint: scored }),
                BenchmarkCase.sync(bench, `rank.query ${count} tabs`, { work: () => Array.map(LOOKUPS, ({ input }) => Rank.query(index, input)), validate, fingerprint: scored }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
