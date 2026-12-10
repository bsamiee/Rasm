import { Query } from '@rasm/search/query';
import { assert, it } from '@effect/vitest';
import { Array, Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ShortText = Schema.String.check(Schema.isMaxLength(24));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { options: {}, left: 'Café!', right: 'cafe', equal: true },
    { options: { sensitivity: 'accent' as const }, left: 'Café', right: 'cafe', equal: false },
    { options: { sensitivity: 'accent' as const }, left: 'CAFÉ', right: 'café', equal: true },
    { options: { sensitivity: 'case' as const }, left: 'Cafe', right: 'cafe', equal: false },
    { options: { sensitivity: 'case' as const }, left: 'café', right: 'cafe', equal: true },
    { options: { sensitivity: 'variant' as const }, left: 'café', right: 'cafe', equal: false },
])('compares $left and $right under $options as $equal', ({ options, left, right, equal }) => {
    const query = new Query(options);
    assert.strictEqual(query.equivalence(left, right), equal);
});

it.prop(
    'Query.default.equivalence is reflexive and symmetric',
    { a: ShortText, b: ShortText },
    ({ a, b }) => {
        const eq = Query.default.equivalence;
        assert.isTrue(eq(a, a));
        assert.strictEqual(eq(a, b), eq(b, a));
    },
    { arbitrary: { seed: 42 } },
);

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

it('ranks Unicode folded candidates, strips leading hyphens, deduplicates multi-alias owners, and preserves original order on blank query', () => {
    const items = [
        { id: 'ligature', names: ['ﬁle manager', 'file tools'] },
        { id: 'arabic', names: ['كِتَابٌ صفحه ۴۲'] },
        { id: 'regex', names: ['price [USD]+(100)?'] },
        { id: 'multi', names: ['alpha beta gamma delta'] },
    ] as const;
    const index = Query.default.index(items, (item) => item.names);

    assert.deepStrictEqual(index.rank('   '), items);
    assert.deepStrictEqual(
        index.rank('file').map((item) => item.id),
        ['ligature'],
    );
    assert.deepStrictEqual(
        index.rank('--كتاب ٤٢').map((item) => item.id),
        ['arabic'],
    );
    assert.deepStrictEqual(
        index.rank('[USD]+(100)?').map((item) => item.id),
        ['regex'],
    );
    assert.deepStrictEqual(
        index.rank('beta alpha').map((item) => item.id),
        ['multi'],
    );
    assert.deepStrictEqual(
        new Query({ outOfOrder: 0 }).index(items, (item) => item.names).rank('beta alpha'),
        [],
    );
    assert.deepStrictEqual(
        index.rank('alpha beta gamma delta').map((item) => item.id),
        ['multi'],
    );
});

it('produces monotonic non-overlapping grapheme-aligned UTF-16 highlight spans across ligatures, combining marks, surrogate pairs, and permuted words', () => {
    const candidates = ['ﬁle', 'cafe\u0301 🚀 launch', 'alpha beta'] as const;
    const index = Query.default.index(candidates, Array.of);

    const ligature = Option.getOrThrow(Array.head(index.matches('fi')));
    assert.deepStrictEqual(ligature.ranges, [[0, 1]]);
    assert.strictEqual(candidates[0].slice(0, 1), 'ﬁ');

    const emoji = Option.getOrThrow(Array.head(index.matches('cafe launch')));
    assert.deepStrictEqual(
        emoji.ranges.map(([start, end]) => candidates[1].slice(start, end)),
        ['cafe\u0301', 'launch'],
    );

    const permuted = Option.getOrThrow(Array.head(index.matches('beta alpha')));
    assert.isTrue(Array.every(permuted.ranges, ([start, end]) => start < end));
    assert.deepStrictEqual(
        permuted.ranges.map(([start, end]) => candidates[2].slice(start, end)),
        ['alpha', 'beta'],
    );
});

it('merges overlapping ligature spans without shrinking end bounds', () => {
    const candidate = 'ﬃle';
    const index = Query.default.index([candidate], Array.of);
    const hit = Option.getOrThrow(Array.head(index.matches('fi')));
    assert.deepStrictEqual(hit.ranges, [[0, 1]]);
    assert.strictEqual(candidate.slice(0, 1), 'ﬃ');
});
