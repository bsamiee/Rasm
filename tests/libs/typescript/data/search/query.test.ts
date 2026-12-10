import { assert, it } from '@effect/vitest';
import { Query } from '@rasm/search/query';
import { Array } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { options: {}, left: 'Café!', right: 'cafe', equal: true },
    { options: { sensitivity: 'accent' as const }, left: 'Café', right: 'cafe', equal: false },
    { options: { sensitivity: 'accent' as const }, left: 'CAFÉ', right: 'café', equal: true },
    { options: { sensitivity: 'case' as const }, left: 'Cafe', right: 'cafe', equal: false },
    { options: { sensitivity: 'case' as const }, left: 'café', right: 'cafe', equal: true },
    { options: { sensitivity: 'variant' as const }, left: 'café', right: 'cafe', equal: false },
    { options: { locales: 'tr' }, left: 'I', right: 'ı', equal: true },
])('compares $left and $right under $options as $equal', ({ options, left, right, equal }) => {
    const query = new Query(options);
    assert.strictEqual(query.equivalence(left, right), equal);
});

it.each([
    { phrase: 'quick brown', text: 'The quick, brown fox', expected: true },
    { phrase: 'quick fox', text: 'The quick brown fox', expected: false },
    { phrase: 'brown quick', text: 'The quick brown fox', expected: false },
    { phrase: 'row', text: 'brown', expected: false },
    { phrase: '   !!!  ', text: 'anything', expected: false },
    { phrase: 'café au lait', text: 'CAFE AU LAIT', expected: true },
])('containsWords($phrase) on $text is $expected', ({ phrase, text, expected }) => {
    assert.strictEqual(Query.default.containsWords(phrase)(text), expected);
});

it.each([
    { query: '   ', ids: ['ligature', 'arabic', 'regex', 'multi'] },
    { query: 'file', ids: ['ligature'] },
    { query: '--كتاب ٤٢', ids: ['arabic'] },
    { query: '[USD]+(100)?', ids: ['regex'] },
    { query: 'beta alpha', ids: ['multi'] },
])('ranks $query by Unicode-folded aliases without duplicating owners', ({ query, ids }) => {
    const items = [
        { id: 'ligature', names: ['ﬁle manager', 'file tools'] },
        { id: 'arabic', names: ['كِتَابٌ صفحه ۴۲'] },
        { id: 'regex', names: ['price [USD]+(100)?'] },
        { id: 'multi', names: ['alpha beta gamma delta'] },
    ];
    assert.deepStrictEqual(
        Query.default
            .index(items, (item) => item.names)
            .rank(query)
            .map(({ id }) => id),
        ids,
    );
});

it('ranks in-order hits first past the permutation limit without losing unordered candidates', () => {
    const ordered = 'alpha beta gamma delta';
    const reversed = 'gamma delta beta alpha';
    const candidates = [reversed, 'alpha beta gamma', ordered];
    assert.deepStrictEqual(Query.default.index(candidates, Array.of).rank(ordered), [ordered, reversed]);
    assert.deepStrictEqual(new Query({ outOfOrder: 0 }).index(candidates, Array.of).rank(ordered), [ordered]);
});

it.each([
    { query: 'fi', name: 'ﬁle', ranges: [[0, 1]] },
    { query: 'f i', name: 'ﬃle', ranges: [[0, 1]] },
    {
        query: 'cafe launch',
        name: 'cafe\u0301 🚀 launch',
        ranges: [
            [0, 5],
            [9, 15],
        ],
    },
    { query: 'ا', name: '𞸀ب', ranges: [[0, 2]] },
    {
        query: 'beta alpha',
        name: 'alpha beta',
        ranges: [
            [0, 5],
            [6, 10],
        ],
    },
] as const)('highlights $query in $name as merged half-open UTF-16 grapheme ranges', ({ query, name, ranges }) => {
    assert.deepStrictEqual(Query.default.index(['unrelated', name], Array.of).matches(query), [{ item: name, name, ranges: [...ranges] }]);
});
