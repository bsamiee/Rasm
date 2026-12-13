import { Grammar } from '@rasm/search/grammar';
import { Query } from '@rasm/search/query';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Option, Record, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type TabRecord = (typeof FEATURED_RECORDS)[number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = { identifiers: Array.make(10_000, 100_000), records: Array.make(50, 500) };

const CAD_TERMS = ['Window Opening', 'Slab Reinforcement', 'Roof Truss', 'Lighting Schedule', 'Steel Column', 'Glass Mullion', 'Curtain Wall', 'Thermal Bridge'];

const FEATURED_IDENTIFIERS = [
    { id: 'wall-a', names: ['Curtain Wall CW-8427', 'Envelope Wall CW-8427'] },
    { id: 'wall-b', names: ['Curtain Wall CW-8427B', 'Envelope Wall CW-8427B'] },
    { id: 'wall-c', names: ['Curtain Wall CW-8427C', 'Envelope Wall CW-8427C'] },
    { id: 'thermal', names: ['Café Thermal TH-1973'] },
    { id: 'file', names: ['ﬁle Elevation EL-3917'] },
    { id: 'arabic', names: ['كِتَابٌ صفحه ۴۲'] },
];

const IDENTIFIER_LOOKUPS = [
    {
        text: 'curtan wall CW-8427',
        ids: ['wall-a', 'wall-b', 'wall-c'],
        ranges: [
            [0, 6],
            [8, 12],
            [13, 15],
            [16, 20],
        ],
    },
    {
        text: 'curtian wall CW-8427',
        ids: ['wall-a', 'wall-b', 'wall-c'],
        ranges: [
            [0, 7],
            [8, 12],
            [13, 15],
            [16, 20],
        ],
    },
    {
        text: 'cafe themral TH-1973',
        ids: ['thermal'],
        ranges: [
            [0, 4],
            [5, 12],
            [13, 15],
            [16, 20],
        ],
    },
    {
        text: 'file elevation EL-3917',
        ids: ['file'],
        ranges: [
            [0, 3],
            [4, 13],
            [14, 16],
            [17, 21],
        ],
    },
    {
        text: 'كتاب صفحه ٤٢',
        ids: ['arabic'],
        ranges: [
            [0, 7],
            [8, 12],
            [13, 15],
        ],
    },
];

const TAB_GRAMMAR = new Grammar({
    scopes: { window: { prefixes: ['/w'] }, pinned: { prefixes: ['/p'] }, audio: { prefixes: ['/a'] }, grouped: { prefixes: ['/g'] } },
    fields: { title: { aliases: ['t'] }, host: { aliases: ['h', 'site'] }, group: { aliases: ['g'] }, path: { aliases: ['u'] } },
    flags: { pinned: { key: 'is', values: ['pinned'] }, audible: { key: 'is', values: ['audible'] } },
});

const HOST_WINDOW_ID = 1;

const FEATURED_RECORDS = [
    { id: 'tab-cafe', title: 'Café Design System Tokens', host: 'tokens.internal', path: '/layers/palette', group: 'Design', pinned: true, audible: false, windowId: 1 },
    { id: 'tab-pr', title: 'GitHub Pull Request 428', host: 'github.com', path: '/rasm/monorepo/pull/428', group: 'Engineering', pinned: false, audible: false, windowId: 1 },
    { id: 'tab-linear', title: 'Linear Issue ENG-901 Performance', host: 'linear.app', path: '/rasm/issue/ENG-901', group: 'Engineering', pinned: false, audible: false, windowId: 1 },
    { id: 'tab-linear-draft', title: 'Linear Issue ENG-901 Draft', host: 'linear.app', path: '/rasm/issue/ENG-901/draft', group: 'Engineering', pinned: false, audible: false, windowId: 2 },
    { id: 'tab-mdn', title: 'MDN CSS Anchor Positioning Guide', host: 'developer.mozilla.org', path: '/en-US/docs/Web/CSS/CSS_anchor_positioning', group: 'Docs', pinned: false, audible: true, windowId: 1 },
];

const RECORD_LOOKUPS = [
    { input: '/p cafe tokens', ids: ['tab-cafe'], scopes: ['pinned'], counts: [0, 0, 0] },
    { input: 'site:github.com "pull request"', ids: ['tab-pr'], scopes: [], counts: [1, 1, 0] },
    { input: 'g:engineering linear -draft', ids: ['tab-linear'], scopes: [], counts: [1, 0, 1] },
    { input: 'is:audible anchor positoning', ids: ['tab-mdn'], scopes: [], counts: [1, 0, 0] },
    { input: 'cafe design tokens', ids: ['tab-cafe'], scopes: [], counts: [0, 0, 0] },
    { input: 'anchor positoning guide', ids: ['tab-mdn'], scopes: [], counts: [0, 0, 0] },
];

const RECORD_FILTERS = {
    pinned: (record: TabRecord) => record.pinned,
    audible: (record: TabRecord) => record.audible,
    title: (record: TabRecord, value: string) => record.title.toLowerCase().includes(value),
    host: (record: TabRecord, value: string) => record.host.toLowerCase().includes(value),
    group: (record: TabRecord, value: string) => record.group.toLowerCase().includes(value),
    path: (record: TabRecord, value: string) => record.path.toLowerCase().includes(value),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const ranked = (index: { readonly rank: (query: string) => readonly { readonly id: string }[] }) => Array.map(IDENTIFIER_LOOKUPS, ({ text }) => Array.map(index.rank(text), Struct.get('id')));

const fieldIndex = (records: readonly TabRecord[]) =>
    Query.default.fields(records, {
        fields: {
            title: { value: Struct.get('title'), weight: 3 },
            host: { value: Struct.get('host'), weight: 2 },
            group: { value: Struct.get('group'), weight: 1.5 },
            path: { value: Struct.get('path'), weight: 1 },
        },
        prior: (_record, index) => (records.length - index) * 0.01,
        grammar: TAB_GRAMMAR,
        matchesScope: (record, scope) => ({ window: record.windowId === HOST_WINDOW_ID, pinned: record.pinned, audio: record.audible, grouped: record.group.length > 0 })[scope],
        matchesFilter: (record, filter) => RECORD_FILTERS[filter.key](record, filter.value.toLowerCase()) !== filter.negated,
    });

const lookups = (index: ReturnType<typeof fieldIndex>) => ({
    targeted: Array.map(RECORD_LOOKUPS, ({ input }) => ({ parsed: TAB_GRAMMAR.parse(input), hits: index.matches(input) })),
    broad: index.matches('workspace sheet'),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/search', () => {
    it('Unicode-folded typo-tolerant index, rank, and highlight', { timeout: 900_000 }, async ({ bench }) => {
        const validate = (ranks: readonly (readonly string[])[]) => assert.deepStrictEqual<unknown>(ranks, Array.map(IDENTIFIER_LOOKUPS, Struct.get('ids')));
        const displayNames = new Map(Array.map(FEATURED_IDENTIFIERS, ({ id, names }) => [id, Array.getUnsafe(names, 0)]));
        const rows = Array.map(SIZES.identifiers, (count) => {
            const corpus = [
                ...FEATURED_IDENTIFIERS,
                ...Array.makeBy(count - FEATURED_IDENTIFIERS.length, (index) => ({
                    id: `document-${index}`,
                    names: [`${Array.getUnsafe(CAD_TERMS, index % CAD_TERMS.length)} Level-${(index % 60) + 1} ${100_000 + index}`, `SPEC-${index}`],
                })),
            ];
            const index = Query.default.index(corpus, Struct.get('names'));
            return [
                BenchmarkCase.sync(bench, `query.index ${count} identifiers`, { work: () => ranked(Query.default.index(corpus, Struct.get('names'))), validate }),
                BenchmarkCase.sync(bench, `index.rank ${count} identifiers`, { work: () => ranked(index), validate }),
                BenchmarkCase.sync(bench, `index.matches ${count} identifiers`, {
                    work: () => Array.map(IDENTIFIER_LOOKUPS, ({ text }) => Array.map(index.matches(text), ({ item, name, ranges }) => ({ id: item.id, name, ranges }))),
                    validate: (hits) =>
                        assert.deepStrictEqual<unknown>(
                            hits,
                            Array.map(IDENTIFIER_LOOKUPS, ({ ids, ranges }) => Array.map(ids, (id) => ({ id, name: Option.fromUndefinedOr(displayNames.get(id)), ranges }))),
                        ),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('field-weighted grammar queries over tab records', async ({ bench }) => {
        const rows = Array.map(SIZES.records, (count) => {
            const records = [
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
            const index = fieldIndex(records);
            const oracle = {
                validate: ({ targeted, broad }: ReturnType<typeof lookups>) => {
                    assert.deepStrictEqual<unknown>(
                        Array.map(targeted, ({ parsed, hits }) => ({
                            ids: Array.map(hits, ({ item }) => item.id),
                            scopes: parsed.scopes,
                            counts: [parsed.filters.length, parsed.phrases.length, parsed.negated.length],
                            spanned: hits.every(({ spans }) => Record.values(spans).some(Array.isReadonlyArrayNonEmpty)),
                        })),
                        Array.map(RECORD_LOOKUPS, ({ ids, scopes, counts }) => ({ ids, scopes, counts, spanned: true })),
                    );
                    assert.strictEqual(broad.length, count - FEATURED_RECORDS.length);
                    assert.strictEqual(broad[0]?.item.id, 'tab-filler-0');
                    assert.isTrue(broad.every(({ spans }) => Array.isReadonlyArrayNonEmpty(spans.title)));
                },
                fingerprint: ({ targeted, broad }: ReturnType<typeof lookups>) => [Array.map(targeted, ({ hits }) => Array.map(hits, ({ item, score }) => [item.id, score])), broad.length],
            };
            return [BenchmarkCase.sync(bench, `query.fields ${count} records`, { work: () => lookups(fieldIndex(records)), ...oracle }), BenchmarkCase.sync(bench, `fields.matches ${count} records`, { work: () => lookups(index), ...oracle })];
        });
        await Oracle.scale(bench, rows);
    });
});
