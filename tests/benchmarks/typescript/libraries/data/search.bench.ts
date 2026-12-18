import { Workload } from '@rasm/bench/workload';
import { Grammar } from '@rasm/search/grammar';
import { Query } from '@rasm/search/query';
import { Array, identity, Option, Record, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARKS = [
    { id: 'wall-a', names: ['Curtain Wall CW-8427', 'Envelope Wall CW-8427'] },
    { id: 'wall-b', names: ['Curtain Wall CW-8427B', 'Envelope Wall CW-8427B'] },
    { id: 'thermal', names: ['Café Thermal TH-1973'] },
    { id: 'file', names: ['ﬁle Elevation EL-3917'] },
    { id: 'arabic', names: ['كِتَابٌ صفحه ۴۲'] },
];
const TERMS = ['Curtain Wall', 'Thermal Bridge', 'Window Opening', 'Steel Column'];
const MARK_QUERIES = [
    [
        'curtan wall CW-8427',
        [
            ['wall-a', 'Curtain Wall CW-8427', ['Curtai', 'Wall', 'CW', '8427']],
            ['wall-b', 'Curtain Wall CW-8427B', ['Curtai', 'Wall', 'CW', '8427']],
        ],
    ],
    ['cafe themral TH-1973', [['thermal', 'Café Thermal TH-1973', ['Café', 'Thermal', 'TH', '1973']]]],
    ['file elevation EL-3917', [['file', 'ﬁle Elevation EL-3917', ['ﬁle', 'Elevation', 'EL', '3917']]]],
    ['كتاب صفحه ٤٢', [['arabic', 'كِتَابٌ صفحه ۴۲', ['كِتَابٌ', 'صفحه', '۴۲']]]],
] as const;
const TABS = [
    { id: 'cafe', title: 'Café Design System Tokens', host: 'tokens.internal', group: 'Design', pinned: true, audible: false },
    { id: 'pull', title: 'GitHub Pull Request 428', host: 'github.com', group: 'Engineering', pinned: false, audible: false },
    { id: 'issue', title: 'Linear Issue ENG-901 Performance', host: 'linear.app', group: 'Engineering', pinned: false, audible: false },
    { id: 'draft', title: 'Linear Issue ENG-901 Draft', host: 'linear.app', group: 'Engineering', pinned: false, audible: false },
    { id: 'guide', title: 'MDN CSS Anchor Positioning Guide', host: 'developer.mozilla.org', group: 'Docs', pinned: false, audible: true },
];
const TAB_QUERIES = { '/p cafe tokens': 'cafe', 'site:github.com "pull request"': 'pull', 'g:engineering linear -draft': 'issue', 'is:audible anchor positoning': 'guide' };
const GRAMMAR = new Grammar({ scopes: { pinned: { prefixes: ['/p'] } }, fields: { host: { aliases: ['site'] }, group: { aliases: ['g'] } }, flags: { audible: { key: 'is', values: ['audible'] } } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const tabIndex = (tabs: typeof TABS) =>
    Query.default.fields(tabs, {
        fields: { title: { value: Struct.get('title'), weight: 3 }, host: { value: Struct.get('host'), weight: 2 }, group: { value: Struct.get('group'), weight: 1 } },
        prior: (_, index) => -index,
        grammar: GRAMMAR,
        matchesScope: (tab, scope) => tab[scope],
        matchesFilter: (tab, { key, value, negated }) => (key === 'audible' ? tab.audible : tab[key].toLowerCase().includes(value.toLowerCase())) !== negated,
    });

const answers = (index: ReturnType<typeof tabIndex>) => [...Record.keys(TAB_QUERIES), 'workspace sheet'].map((query) => index.matches(query).map(({ item, spans }) => [item.id, spans.title.length > 0]));

const highlighted = (index: ReturnType<typeof Query.default.index<(typeof MARKS)[number]>>) =>
    MARK_QUERIES.map(([query]) => [
        query,
        index.matches(query).map(({ item, name, ranges }) => {
            const text = Option.getOrThrow(name);
            return [item.id, text, ranges.map(([start, end]) => text.slice(start, end))];
        }),
    ]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/search', () => {
    it('typo-tolerant name index and highlighted matches', async ({ bench }) => {
        await Workload.measure(
            bench,
            [10_000, 100_000].map((count) => {
                const names = [...MARKS, ...Array.makeBy(count - MARKS.length, (index) => ({ id: `sheet-${index}`, names: [`${Array.getUnsafe(TERMS, index % TERMS.length)} Level-${(index % 60) + 1} ${100_000 + index}`, `SPEC-${index}`] }))];
                return [count, { names, index: Query.default.index(names, Struct.get('names')) }] as const;
            }),
            (workload) => [
                workload('query.index names', { work: ({ names }) => Query.default.index(names, Struct.get('names')), verify: (index) => assert.deepStrictEqual<unknown>(highlighted(index), MARK_QUERIES), digest: highlighted, cost: identity }),
                workload('index.matches names', { work: ({ index }) => highlighted(index), verify: (found) => assert.deepStrictEqual<unknown>(found, MARK_QUERIES), cost: identity }),
            ],
        );
    });

    it('field-weighted index and grammar queries over browser tabs', async ({ bench }) => {
        await Workload.measure(
            bench,
            [100, 1000].map((count) => {
                const sheets = Array.makeBy(count - TABS.length, (index) => ({ id: `sheet-${index}`, title: `Workspace Sheet ${10_000 + index}`, host: `host-${index % 17}.example.org`, group: `Batch ${index % 11}`, pinned: false, audible: false }));
                const tabs = [...TABS, ...sheets];
                return [count, { tabs, index: tabIndex(tabs), expected: [...Record.values(TAB_QUERIES).map((id) => [[id, true]]), sheets.map(({ id }) => [id, true])] }] as const;
            }),
            (workload) => [
                workload('query.fields tabs', { work: ({ tabs }) => tabIndex(tabs), verify: (index, { expected }) => assert.deepStrictEqual<unknown>(answers(index), expected), digest: answers, cost: identity }),
                workload('fields.matches tabs', { work: ({ index }) => answers(index), verify: (found, { expected }) => assert.deepStrictEqual<unknown>(found, expected), cost: identity }),
            ],
        );
    });
});
