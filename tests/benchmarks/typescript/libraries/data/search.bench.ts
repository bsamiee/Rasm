import { Workload } from '@rasm/bench/workload';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ranker = () => SearchMatcher.default.rank({ fields: { names: { value: ({ names }: (typeof MARKS)[number]) => names } } });

// --- [FIXTURES] ------------------------------------------------------------------------

const MARKS = [
    { id: 'wall-a', names: ['Curtain Wall CW-8427', 'Envelope CW-8427'] },
    { id: 'wall-b', names: ['Curtain Wall CW-8427B', 'Envelope CW-8427B'] },
    { id: 'thermal', names: ['Café Thermal TH-1973'] },
    { id: 'file', names: ['ﬁle Elevation EL-3917'] },
    { id: 'arabic', names: ['كِتَابٌ صفحه ۴۲'] },
    { id: 'joinery', names: ['Quarter Oak Joinery'] },
];
const SHEETS = ['Curtain Wall', 'Thermal Bridge', 'Window Opening', 'Steel Column'];
const KEYSTROKES = [
    { kind: 'word', queries: ['file elevatio', 'file elevation'], id: 'file' },
    { kind: 'misspelling', queries: ['cafe themra', 'cafe themral'], id: 'thermal' },
    { kind: 'initials', queries: ['qo', 'qoj'], id: 'joinery' },
];

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/search', () => {
    it('words, typos and initials over names, for a new list and on every keystroke', async ({ bench }) => {
        await Workload.measure(
            bench,
            [1000, 10_000].map((count) => {
                const marks = [...MARKS, ...Array.makeBy(count - MARKS.length, (index) => ({ id: `sheet-${index}`, names: [`${Array.getUnsafe(SHEETS, index % SHEETS.length)} Level-${(index % 60) + 1} ${100_000 + index}`, `SPEC-${index}`] }))];
                return [count, { marks, rank: ranker() }] as const;
            }),
            (workload) => [
                workload('rank new names', { work: ({ marks }) => ranker()(marks, 'qoj').map(({ item }) => item.id), verify: (ids) => assert.deepStrictEqual(ids, ['joinery']) }),
                ...KEYSTROKES.map(({ kind, queries, id }) =>
                    workload(`rank names by ${kind}`, {
                        work: ({ marks, rank }) => queries.map((query) => rank(marks, query).map(({ item }) => item.id)),
                        verify: (found) =>
                            assert.deepStrictEqual(
                                found,
                                queries.map(() => [id]),
                            ),
                    }),
                ),
            ],
        );
    });
});
