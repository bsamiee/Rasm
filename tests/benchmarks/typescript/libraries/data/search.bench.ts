import { Workload } from '@rasm/bench/workload';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ranker = () => SearchMatcher.default.rank({ fields: { names: { value: ({ names }: (typeof MARKS)[number]) => names } } });

const highlighted = (rank: ReturnType<typeof ranker>, marks: typeof MARKS) =>
    ANSWERS.map(([query]) => [
        query,
        rank(marks, query)
            .slice(0, 50)
            .map(({ item, ranges }) => [item.id, item.names.flatMap((name, at) => ranges('names', at).map(([start, end]) => name.slice(start, end)))]),
    ]);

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
const ANSWERS = [
    ['z', []],
    [
        'curtan CW-8427',
        [
            ['wall-a', ['Curtai', 'CW-8427', 'CW-8427']],
            ['wall-b', ['Curtai', 'CW-8427', 'CW-8427']],
        ],
    ],
    ['cafe themral TH-1973', [['thermal', ['Café', 'Thermal', 'TH-1973']]]],
    ['file elevation', [['file', ['ﬁle', 'Elevation']]]],
    ['كتاب ٤٢', [['arabic', ['كِتَابٌ', '۴۲']]]],
    ['qoj', [['joinery', ['Q', 'O', 'J']]]],
] as const;

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/search', () => {
    it('words, typos and initials over names, on every keystroke and after a list changes', async ({ bench }) => {
        await Workload.measure(
            bench,
            [1000, 10_000].map((count) => {
                const marks = [...MARKS, ...Array.makeBy(count - MARKS.length, (index) => ({ id: `sheet-${index}`, names: [`${Array.getUnsafe(SHEETS, index % SHEETS.length)} Level-${(index % 60) + 1} ${100_000 + index}`, `SPEC-${index}`] }))];
                const rank = ranker();
                return [count, { marks, rank, changed: () => [...marks] }] as const;
            }),
            (workload) => [
                workload('rank new names', { work: ({ marks }) => ranker()(marks, 'qoj').map(({ item }) => item.id), verify: (ids) => assert.deepStrictEqual(ids, ['joinery']) }),
                workload('rank changed names', { work: ({ changed, rank }) => rank(changed(), 'qoj').map(({ item }) => item.id), verify: (ids) => assert.deepStrictEqual(ids, ['joinery']) }),
                workload('rank names', {
                    work: ({ marks, rank }) => ({ found: highlighted(rank, marks), lettered: rank(marks, 's').length }),
                    verify: ({ found, lettered }, { marks }) => assert.deepStrictEqual<unknown>({ found, lettered }, { found: ANSWERS, lettered: marks.filter(({ names }) => /s/iv.test(names.join(' '))).length }),
                }),
            ],
        );
    });
});
