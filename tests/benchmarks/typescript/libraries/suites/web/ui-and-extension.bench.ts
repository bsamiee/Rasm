import { Color } from '@rasm/color/color';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Grammar } from '@rasm/search/grammar';
import { Query } from '@rasm/search/query';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { BenchEnvironment } from '@rasm/testing/bench/environment';
import { HeapProfiler } from '@rasm/testing/bench/heap';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Rank } from '@rasm/varaq/rank';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Theme } from '@rasm/web-ui/theme';
import { spaces } from 'colorjs.io/fn';
import { Array, Boolean, Effect, Number, Option, Order, Record, Result, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BACKDROPS = Array.make(Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1]));

const TONAL_SEEDS = Array.make(
    { seed: 'oklch(0.68 0.18 288)', accent: 'oklch(0.62 0.17 155)' },
    { seed: 'oklch(0.66 0.16 65)', accent: 'oklch(0.58 0.17 250)' },
    { seed: 'oklch(0.60 0.19 25)', accent: 'oklch(0.64 0.16 195)' },
    { seed: 'oklch(0.62 0.17 152)', accent: 'oklch(0.60 0.18 310)' },
    { seed: 'oklch(0.64 0.17 215)', accent: 'oklch(0.61 0.18 40)' },
    { seed: 'oklch(0.63 0.18 335)', accent: 'oklch(0.62 0.16 125)' },
    { seed: 'oklch(0.65 0.15 105)', accent: 'oklch(0.59 0.18 275)' },
);

const STRIP_COUNTS = Array.make(10, 100, 1000);

const TAB_SEARCH_COUNTS = Array.make(50, 500);

const RANK_COUNTS = Array.make(10, 100, 1000);

const TAB_GRAMMAR = new Grammar({
    scopes: { window: { prefixes: ['/w'] }, pinned: { prefixes: ['/p'] }, audio: { prefixes: ['/a'] }, grouped: { prefixes: ['/g'] } },
    fields: { title: { aliases: ['t'] }, host: { aliases: ['h', 'site'] }, group: { aliases: ['g'] }, path: { aliases: ['u'] } },
    flags: { pinned: { key: 'is', values: ['pinned'] }, audible: { key: 'is', values: ['audible'] } },
});

const FEATURED_RECORDS = Array.make(
    { id: 'tab-cafe', title: 'Café Design System Tokens', host: 'tokens.internal', path: '/layers/palette', group: 'Design', pinned: true, audible: false, windowId: 1 },
    { id: 'tab-pr', title: 'GitHub Pull Request 428', host: 'github.com', path: '/rasm/monorepo/pull/428', group: 'Engineering', pinned: false, audible: false, windowId: 1 },
    { id: 'tab-linear', title: 'Linear Issue ENG-901 Performance', host: 'linear.app', path: '/rasm/issue/ENG-901', group: 'Engineering', pinned: false, audible: false, windowId: 1 },
    { id: 'tab-linear-draft', title: 'Linear Issue ENG-901 Draft', host: 'linear.app', path: '/rasm/issue/ENG-901/draft', group: 'Engineering', pinned: false, audible: false, windowId: 2 },
    { id: 'tab-mdn', title: 'MDN CSS Anchor Positioning Guide', host: 'developer.mozilla.org', path: '/en-US/docs/Web/CSS/CSS_anchor_positioning', group: 'Docs', pinned: false, audible: true, windowId: 1 },
);

const RECORD_LOOKUPS = Array.make(
    {
        input: '/p cafe tokens',
        expectedIds: ['tab-cafe'],
        scopes: ['pinned'],
        filterCount: 0,
        phraseCount: 0,
        negatedCount: 0,
    },
    {
        input: 'site:github.com "pull request"',
        expectedIds: ['tab-pr'],
        scopes: [],
        filterCount: 1,
        phraseCount: 1,
        negatedCount: 0,
    },
    {
        input: 'g:engineering linear -draft',
        expectedIds: ['tab-linear'],
        scopes: [],
        filterCount: 1,
        phraseCount: 0,
        negatedCount: 1,
    },
    {
        input: 'is:audible anchor positoning',
        expectedIds: ['tab-mdn'],
        scopes: [],
        filterCount: 1,
        phraseCount: 0,
        negatedCount: 0,
    },
    {
        input: 'cafe design tokens',
        expectedIds: ['tab-cafe'],
        scopes: [],
        filterCount: 0,
        phraseCount: 0,
        negatedCount: 0,
    },
    {
        input: 'anchor positoning guide',
        expectedIds: ['tab-mdn'],
        scopes: [],
        filterCount: 0,
        phraseCount: 0,
        negatedCount: 0,
    },
);

const HOST_WINDOW_ID = 1;
const HOST_TAB_ID = 1;
const BASE_TIMESTAMP = 1_760_000_000_000;
const MRU_ORDER = Order.Tuple([Order.flip(Boolean.Order), Order.flip(Number.Order), Order.flip(Number.Order), Number.Order]);

const VARAQ_LOOKUPS = Array.make(
    { input: '/p design', expected: ['tab:3'] },
    { input: '/a podcast', expected: ['tab:4'] },
    { input: '/dup', expected: ['tab:6', 'tab:7'] },
    { input: '/g engineering metrics', expected: ['tab:5'] },
    { input: '/c archive', expected: ['closed:closed-1'] },
    { input: 'h:docs.rs effect', expected: ['tab:2'] },
    { input: 'design system tokens', expected: ['tab:3'] },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const alphaOf = (color: Color): number => color.alpha ?? 1;

const assertThemeCss = (css: string, expected: string) => {
    assert.strictEqual(css, expected);
    assert.include(css, '@layer reset, tokens, base, vendor, components, motion, app;');
    assert.include(css, '@layer tokens {');
    assert.include(css, '@property --radius');
    assert.include(css, '@custom-media --columns-2');
    assert.include(css, '--space-s:');
    assert.include(css, '--ease-spatial:');
};

const assertShadowCss = (css: string, expected: string) => {
    assert.strictEqual(css, expected);
    assert.include(css, '@layer reset, tokens, base, vendor, components, motion, app;');
    assert.include(css, '@layer tokens {');
    assert.include(css, ':host, :host > [popover]');
    assert.notInclude(css, '@property');
    assert.notInclude(css, '@custom-media');
};

const assertGlass = (scheme: ColorScheme, solved: Result.Result.Success<ReturnType<typeof Material.glass>>) => {
    const required = Option.getOrThrow(scheme.level('muted'));
    Array.make('light' as const, 'dark' as const).forEach((modeName) => {
        const mode = solved[modeName];
        const alpha = alphaOf(mode.start);
        assert.isAbove(alpha, 0);
        assert.isAtMost(alpha, 1);
        assert.strictEqual(alphaOf(mode.end), alpha);
        assert.isTrue(Number.between(alphaOf(mode.hairline), { minimum: 0, maximum: 1 }));
        assert.isTrue(Number.between(alphaOf(mode.specular), { minimum: 0, maximum: 1 }));
        const view = scheme.viewing[modeName].view();
        const surfaces = Array.flatMap(Array.make(mode.start, mode.end), (stop) => Array.map(BACKDROPS, (backdrop) => stop.compositeOver(backdrop)));
        assert.isTrue(Array.make(mode.ink, mode.inkMuted, mode.ring).every((ink) => ink.meetsMinimum(surfaces, required, view)));
    });
};

const buildRecords = (count: number) => [
    ...FEATURED_RECORDS,
    ...Array.makeBy(count - FEATURED_RECORDS.length, (index) => ({
        id: `tab-filler-${index}`,
        title: `Workspace Sheet ${10_000 + index} Section ${(index % 24) + 1}`,
        host: `workspace-${index % 17}.example.org`,
        path: `/catalog/sheet/${index}`,
        group: `Batch-${index % 11}`,
        pinned: false,
        audible: false,
        windowId: (index % 3) + 1,
    })),
];

const RECORD_FILTER_MATCHERS = {
    pinned: (record: (typeof FEATURED_RECORDS)[number]) => record.pinned,
    audible: (record: (typeof FEATURED_RECORDS)[number]) => record.audible,
    title: (record: (typeof FEATURED_RECORDS)[number], value: string) => record.title.toLowerCase().includes(value),
    host: (record: (typeof FEATURED_RECORDS)[number], value: string) => record.host.toLowerCase().includes(value),
    group: (record: (typeof FEATURED_RECORDS)[number], value: string) => record.group.toLowerCase().includes(value),
    path: (record: (typeof FEATURED_RECORDS)[number], value: string) => record.path.toLowerCase().includes(value),
} as const;

const indexRecords = (records: ReturnType<typeof buildRecords>) =>
    Query.default.fields(records, {
        fields: {
            title: { value: Struct.get('title'), weight: 3 },
            host: { value: Struct.get('host'), weight: 2 },
            group: { value: Struct.get('group'), weight: 1.5 },
            path: { value: Struct.get('path'), weight: 1 },
        },
        prior: (_record, index) => (records.length - index) * 0.01,
        grammar: TAB_GRAMMAR,
        matchesScope: (record, scope) => Record.get({ window: record.windowId === HOST_WINDOW_ID, pinned: record.pinned, audio: record.audible, grouped: record.group.length > 0 }, scope).pipe(Option.getOrElse(() => false)),
        matchesFilter: (record, filter) => RECORD_FILTER_MATCHERS[filter.key](record, filter.value.toLowerCase()) !== filter.negated,
    });

const runRecordLookups = (index: ReturnType<typeof indexRecords>) => ({
    targeted: RECORD_LOOKUPS.map(({ input }) => ({ parsed: TAB_GRAMMAR.parse(input), hits: index.matches(input) })),
    broad: index.matches('workspace sheet'),
});

const assertRecordLookups = (results: ReturnType<typeof runRecordLookups>, count: number) => {
    assert.strictEqual(results.targeted.length, RECORD_LOOKUPS.length);
    results.targeted.forEach(({ parsed, hits }, index) => {
        const expected = Array.getUnsafe(RECORD_LOOKUPS, index);
        assert.deepStrictEqual(parsed.scopes, expected.scopes);
        assert.strictEqual(parsed.filters.length, expected.filterCount);
        assert.strictEqual(parsed.phrases.length, expected.phraseCount);
        assert.strictEqual(parsed.negated.length, expected.negatedCount);
        assert.deepStrictEqual(
            hits.map(({ item }) => item.id),
            expected.expectedIds,
        );
        assert.isTrue(hits.every(({ spans }) => spans.title.length + spans.host.length + spans.group.length + spans.path.length > 0));
    });
    assert.strictEqual(results.broad.length, count - FEATURED_RECORDS.length);
    assert.strictEqual(results.broad[0]?.item.id, 'tab-filler-0');
    assert.isTrue(results.broad.every(({ spans }) => spans.title.length > 0));
};

const makeTab = ({
    id,
    windowId = HOST_WINDOW_ID,
    index,
    title,
    url,
    pinned = false,
    audible = false,
    muted = false,
    asleep = false,
    active = false,
    groupId = Rank.TAB_GROUP_ID_NONE,
    groupTitle = '',
    splitViewId = Rank.SPLIT_VIEW_ID_NONE,
    lastAccessed,
}: {
    readonly id: number;
    readonly windowId?: number;
    readonly index: number;
    readonly title: string;
    readonly url: string;
    readonly pinned?: boolean;
    readonly audible?: boolean;
    readonly muted?: boolean;
    readonly asleep?: boolean;
    readonly active?: boolean;
    readonly groupId?: number;
    readonly groupTitle?: string;
    readonly splitViewId?: number;
    readonly lastAccessed: number;
}) => Rank.Tab.make({ id, windowId, index, title, url, ...Rank.parseUrl(url), pinned, audible, muted, asleep, active, groupId, groupTitle, splitViewId, lastAccessed });

const buildVaraqSource = (count: number) => {
    const featured = Array.make(
        makeTab({ id: HOST_TAB_ID, index: 0, title: 'Rasm Command Center', url: 'https://rasm.dev/workspace', active: true, lastAccessed: BASE_TIMESTAMP - 5000 }),
        makeTab({ id: 2, index: 1, title: 'Effect Runtime Docs', url: 'https://docs.rs/effect/latest', lastAccessed: BASE_TIMESTAMP + 9000 }),
        makeTab({ id: 3, index: 2, title: 'Design System Tokens', url: 'https://design.rasm.dev/tokens', pinned: true, lastAccessed: BASE_TIMESTAMP + 8000 }),
        makeTab({ id: 4, index: 3, title: 'Systems Podcast Episode 42', url: 'https://audio.example.net/podcast/42', audible: true, lastAccessed: BASE_TIMESTAMP + 7000 }),
        makeTab({ id: 5, index: 4, title: 'Engineering Metrics Board', url: 'https://metrics.rasm.dev/dashboard', groupId: 11, groupTitle: 'Engineering', lastAccessed: BASE_TIMESTAMP + 6000 }),
        makeTab({ id: 6, index: 5, title: 'Release Checklist', url: 'https://ops.rasm.dev/release/v1', splitViewId: 4, lastAccessed: BASE_TIMESTAMP + 5000 }),
        makeTab({ id: 7, index: 6, title: 'Release Checklist Mirror', url: 'https://ops.rasm.dev/release/v1', splitViewId: 4, lastAccessed: BASE_TIMESTAMP + 4000 }),
        makeTab({ id: 8, index: 7, title: 'Dormant Build Report', url: 'https://ci.rasm.dev/runs/881', asleep: true, windowId: 2, lastAccessed: BASE_TIMESTAMP + 3000 }),
    );
    const filler = Array.makeBy(count - featured.length, (offset) => {
        const id = featured.length + offset + 1;
        return makeTab({
            id,
            windowId: (offset % 2) + 1,
            index: featured.length + offset,
            title: `Catalog Entry ${20_000 + offset}`,
            url: `https://catalog-${offset % 19}.example.org/item/${id}`,
            lastAccessed: BASE_TIMESTAMP - (offset + 10) * 1000,
        });
    });
    const open = [...filler.toReversed(), ...featured.toReversed()];
    const closed = Array.make(
        Rank.Closed.make({
            sessionId: 'closed-1',
            title: 'Archive Specification Notes',
            url: 'https://archive.rasm.dev/spec',
            ...Rank.parseUrl('https://archive.rasm.dev/spec'),
            lastModified: BASE_TIMESTAMP + 2000,
        }),
        Rank.Closed.make({
            sessionId: 'closed-2',
            title: 'Legacy Reference Index',
            url: 'https://legacy.example.org/index',
            ...Rank.parseUrl('https://legacy.example.org/index'),
            lastModified: BASE_TIMESTAMP + 1000,
        }),
    );
    const visits: Record.ReadonlyRecord<string, number> = {
        '2': BASE_TIMESTAMP + 50_000,
        '3': BASE_TIMESTAMP + 40_000,
        '5': BASE_TIMESTAMP + 30_000,
        '4': BASE_TIMESTAMP + 20_000,
    };
    return { unsorted: open, source: { open: Rank.recent(open, visits, HOST_TAB_ID), closed, hostWindowId: HOST_WINDOW_ID }, visits };
};

const assertRecentOrder = (sorted: readonly (typeof Rank.Tab.Type)[], visits: Record.ReadonlyRecord<string, number>, count: number) => {
    assert.strictEqual(sorted.length, count);
    assert.deepStrictEqual(sorted.slice(0, 5).map(Struct.get('id')), [HOST_TAB_ID, 2, 3, 5, 4]);
    const keyOf = (tab: typeof Rank.Tab.Type) => [tab.id === HOST_TAB_ID, visits[`${tab.id}`] ?? 0, tab.lastAccessed, tab.id] as const;
    assert.isTrue(Array.window(sorted, 2).every(([left, right]) => MRU_ORDER(keyOf(left), keyOf(right)) <= 0));
};

const assertVaraqLookups = (results: readonly (readonly { readonly entry: typeof Rank.Entry.Type }[])[]) =>
    assert.deepStrictEqual(
        results.map((hits) => hits.map(({ entry }) => Rank.entryKey(entry))),
        VARAQ_LOOKUPS.map(Struct.get('expected')),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-ui, @rasm/color/theme, @rasm/search, and @rasm/varaq headless workloads', () => {
    it('Theme.default CSS and shadow CSS materialization and memoization', async ({ bench }) => {
        const expectedCss = Result.getOrThrow(Theme.default.toCss());
        const expectedShadowCss = Result.getOrThrow(Theme.default.toShadowCss());
        assertThemeCss(expectedCss, expectedCss);
        assertShadowCss(expectedShadowCss, expectedShadowCss);
        await bench.compare(
            BenchmarkCase.sync(bench, 'theme.default.toCss (fresh materialize)', {
                work: () => Result.getOrThrow(Theme.make({}).toCss()),
                validate: (css) => assertThemeCss(css, expectedCss),
            }),
            BenchmarkCase.sync(bench, 'theme.default.toShadowCss (fresh materialize)', {
                work: () => Result.getOrThrow(Theme.make({}).toShadowCss()),
                validate: (css) => assertShadowCss(css, expectedShadowCss),
            }),
            BenchmarkCase.sync(bench, 'theme.default.toCss (warm memoized)', {
                work: () => Result.getOrThrow(Theme.default.toCss()),
                validate: (css) => assertThemeCss(css, expectedCss),
            }),
            BenchmarkCase.sync(bench, 'theme.default.toShadowCss (warm memoized)', {
                work: () => Result.getOrThrow(Theme.default.toShadowCss()),
                validate: (css) => assertShadowCss(css, expectedShadowCss),
            }),
        );
        const ops = 20;
        const run = Effect.sync(() => {
            Array.makeBy(ops, () => [Result.getOrThrow(Theme.make({}).toCss()).length, Result.getOrThrow(Theme.make({}).toShadowCss()).length]);
        });
        await Effect.runPromise(
            BenchEnvironment.measureAllocations()
                ? HeapProfiler.measure({ run }, ops).pipe(
                      Effect.tap(({ churnBytesPerOp, externalAndArrayBufferBytes, retainedArrayBufferBytes }) =>
                          Effect.sync(() => {
                              assert.isTrue(globalThis.Number.isFinite(churnBytesPerOp) && churnBytesPerOp >= 0);
                              assert.isAtMost(externalAndArrayBufferBytes, 0);
                              assert.isAtMost(retainedArrayBufferBytes, 0);
                          }),
                      ),
                  )
                : Effect.void,
        );
    });

    it('Material.glass contrast solver across ColorScheme.default and derived tonal schemes', async ({ bench }) => {
        const tonalSchemes = Array.map(TONAL_SEEDS, ({ seed, accent }) => Result.getOrThrow(ColorScheme.derive({ seeds: { accent: seed }, variant: { _tag: 'Tonal', accent } })));
        const allSchemes = Array.prepend(tonalSchemes, ColorScheme.default);
        const batches = Array.make(Array.of(ColorScheme.default), allSchemes);
        const registrations = Array.map(batches, (schemes) => [
            BenchmarkCase.sync(bench, `material.glass ${schemes.length} ${schemes.length === 1 ? 'default scheme' : 'default+tonal schemes'}`, {
                work: () => Array.map(schemes, (scheme) => Result.getOrThrow(Material.glass({ scheme, backdrops: BACKDROPS }))),
                validate: (solved) => {
                    assert.strictEqual(solved.length, schemes.length);
                    solved.forEach((glass, index) => assertGlass(Array.getUnsafe(schemes, index), glass));
                },
                fingerprint: (solved) => solved.map(({ light, dark }) => [alphaOf(light.start), alphaOf(dark.start), alphaOf(light.hairline), alphaOf(dark.hairline)]),
            }),
        ]);
        await Oracle.scale(bench, registrations);
    });

    it('FocusStrip.Layout and FocusStrip.place scaling across 10, 100, and 1,000 items', async ({ bench }) => {
        const coupled = (left: number, right: number) => left % 8 === 2 && right === left + 1;
        const windowedLayout = FocusStrip.Layout.make({ heroWidth: 224, neighborScale: 0.825, heroGap: 16, outerGap: 8, coupledGap: 4, mode: 'spatial-anchor', slots: 7 });
        const registrations = Array.map(STRIP_COUNTS, (count) => {
            const fullLayout = FocusStrip.Layout.make({ heroWidth: 224, neighborScale: 0.825, heroGap: 16, outerGap: 8, coupledGap: 4, mode: 'spatial-anchor', slots: count });
            const active = Math.floor(count / 2);
            return [
                BenchmarkCase.sync(bench, `focus-strip.place full ${count} items`, {
                    work: () => FocusStrip.place(fullLayout, { count, active, coupled }),
                    validate: (placed) => {
                        assert.strictEqual(placed.items.length, count);
                        assert.isAbove(placed.totalWidth, count * fullLayout.heroWidth * fullLayout.neighborScale);
                        assert.isTrue(placed.items.every((item, slot) => item.index === slot && item.slot === slot && item.active === (slot === active) && item.scale === (slot === active ? 1 : fullLayout.neighborScale)));
                        assert.isTrue(Array.window(placed.items, 2).every(([left, right]) => left.x < right.x));
                        assert.strictEqual(placed.couplings.length, Array.makeBy(count - 1, (index) => index).filter((index) => coupled(index, index + 1)).length);
                    },
                    fingerprint: (placed) => [placed.totalWidth, placed.heroX, placed.items.length, placed.couplings.length],
                }),
                BenchmarkCase.sync(bench, `focus-strip.window+place sweep ${count} items`, {
                    work: () =>
                        Array.makeBy(count, (index) => {
                            const range = FocusStrip.window({ count, active: index, slots: windowedLayout.slots, mode: windowedLayout.mode });
                            return { range, placed: FocusStrip.place(windowedLayout, { count, active: index, window: range, coupled }) };
                        }),
                    validate: (steps) => {
                        assert.strictEqual(steps.length, count);
                        assert.isTrue(
                            steps.every(({ range, placed }, index) => {
                                const visible = range.end - range.start;
                                return range.beforeCount + visible + range.afterCount === count && index >= range.start && index < range.end && placed.items.length === visible && Array.window(placed.items, 2).every(([left, right]) => left.x < right.x);
                            }),
                        );
                    },
                    fingerprint: (steps) => steps.map(({ placed }) => placed.heroX),
                }),
            ];
        });
        await Oracle.scale(bench, registrations);
    });

    it('@rasm/search Query.default.fields and Grammar.parse across 50 and 500 tab records', async ({ bench }) => {
        const cases = Array.map(TAB_SEARCH_COUNTS, (count) => {
            const records = buildRecords(count);
            return { count, records, index: indexRecords(records) };
        });
        const registrations = Array.map(cases, ({ count, records, index }) => [
            BenchmarkCase.sync(bench, `search.fields+grammar cold ${count} records`, {
                work: () => runRecordLookups(indexRecords(records)),
                validate: (results) => assertRecordLookups(results, count),
                fingerprint: ({ targeted, broad }) => [targeted.map(({ hits }) => hits.map(({ item, score }) => [item.id, score])), broad.length],
            }),
            BenchmarkCase.sync(bench, `search.fields+grammar warm ${count} records`, {
                work: () => runRecordLookups(index),
                validate: (results) => assertRecordLookups(results, count),
                fingerprint: ({ targeted, broad }) => [targeted.map(({ hits }) => hits.map(({ item, score }) => [item.id, score])), broad.length],
            }),
        ]);
        await Oracle.scale(bench, registrations);
    });

    it('@rasm/varaq/rank Rank.recent and Rank.search across 10, 100, and 1,000 tabs', async ({ bench }) => {
        const cases = Array.map(RANK_COUNTS, (count) => {
            const { unsorted, source, visits } = buildVaraqSource(count);
            return { count, unsorted, source, visits, index: Rank.index(source) };
        });
        const registrations = Array.map(cases, ({ count, unsorted, source, visits, index }) => [
            BenchmarkCase.sync(bench, `varaq.rank.recent ${count} tabs`, {
                work: () => Rank.recent(unsorted, visits, HOST_TAB_ID),
                validate: (sorted) => assertRecentOrder(sorted, visits, count),
                fingerprint: (sorted) => sorted.map(Struct.get('id')),
            }),
            BenchmarkCase.sync(bench, `varaq.rank.search cold ${count} tabs`, {
                work: () => VARAQ_LOOKUPS.map(({ input }) => Rank.search(source, input)),
                validate: assertVaraqLookups,
                fingerprint: (results) => results.map((hits) => hits.map(({ entry, score }) => [Rank.entryKey(entry), score])),
            }),
            BenchmarkCase.sync(bench, `varaq.rank.query warm ${count} tabs`, {
                work: () => VARAQ_LOOKUPS.map(({ input }) => Rank.query(index, input)),
                validate: assertVaraqLookups,
                fingerprint: (results) => results.map((hits) => hits.map(({ entry, score }) => [Rank.entryKey(entry), score])),
            }),
        ]);
        await Oracle.scale(bench, registrations);
        const largest = Array.lastNonEmpty(cases);
        const ops = 25;
        const run = Effect.sync(() => {
            Array.makeBy(ops, () => [Rank.recent(largest.unsorted, largest.visits, HOST_TAB_ID).length, VARAQ_LOOKUPS.map(({ input }) => Rank.query(largest.index, input).length)]);
        });
        await Effect.runPromise(
            BenchEnvironment.measureAllocations()
                ? HeapProfiler.measure({ run }, ops).pipe(
                      Effect.tap(({ churnBytesPerOp, externalAndArrayBufferBytes, retainedArrayBufferBytes }) =>
                          Effect.sync(() => {
                              assert.isTrue(globalThis.Number.isFinite(churnBytesPerOp) && churnBytesPerOp >= 0);
                              assert.isAtMost(externalAndArrayBufferBytes, 0);
                              assert.isAtMost(retainedArrayBufferBytes, 0);
                          }),
                      ),
                  )
                : Effect.void,
        );
    });
});
