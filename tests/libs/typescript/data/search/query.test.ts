import { assert, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { Grammar } from '@rasm/search/grammar';
import { Query } from '@rasm/search/query';
import { Array, Option, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { options: {}, left: 'Café!', right: 'cafe', equal: true },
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
    assert.deepStrictEqual(Query.default.index(['unrelated', name], Array.of).matches(query), [{ item: name, name: Option.some(name), ranges: [...ranges] }]);
});

it('short-circuits index.matches on empty and blank queries in input order', () => {
    const first = { id: 'first', names: ['Zeta'] };
    const second = { id: 'second', names: [] };
    const third = { id: 'third', names: ['Alpha'] };
    const indexed = Query.default.index([first, second, third], ({ names }) => names);
    assert.deepStrictEqual(indexed.matches(''), [
        { item: first, name: Option.some('Zeta'), ranges: [] },
        { item: second, name: Option.none(), ranges: [] },
        { item: third, name: Option.some('Alpha'), ranges: [] },
    ]);
    assert.deepStrictEqual(indexed.matches('   '), indexed.matches(''));
});

it.each([
    { text: '', ranges: [[0, 2]] as const, expected: [] },
    { text: 'hello', ranges: [] as const, expected: [{ text: 'hello', matched: false }] },
    { text: 'hello', ranges: [[0, 5]] as const, expected: [{ text: 'hello', matched: true }] },
    {
        text: 'hello world',
        ranges: [
            [6, 11],
            [-4, 5],
        ] as const,
        expected: [
            { text: 'hello', matched: true },
            { text: ' ', matched: false },
            { text: 'world', matched: true },
        ],
    },
    {
        text: 'abcdef',
        ranges: [
            [1, 4],
            [2, 5],
            [5, 6],
        ] as const,
        expected: [
            { text: 'a', matched: false },
            { text: 'bcdef', matched: true },
        ],
    },
])('partitions $text with Query.segments($ranges) without empty or adjacent same-state runs', ({ text, ranges, expected }) => {
    assert.deepStrictEqual(Query.segments(text, ranges), expected);
});

it.prop(
    'reconstructs any text through Query.segments and marks every covered code unit',
    {
        text: Schema.String,
        ranges: Schema.Array(Schema.Tuple([Schema.Int, Schema.Int])),
    },
    ({ text, ranges }) => {
        const period = text.length + 2;
        const spans = ranges.map(([start, end]) => [start % period, end % period] as const);
        const segments = Query.segments(text, spans);
        assert.strictEqual(segments.map((segment) => segment.text).join(''), text);
        assert.deepStrictEqual(
            segments.flatMap((segment) => Array.replicate(segment.matched, segment.text.length)),
            text.length === 0 ? [] : Array.makeBy(text.length, (at) => spans.some(([start, end]) => start <= at && at < end)),
        );
        segments.forEach((segment) => {
            assert.isTrue(segment.text.length > 0);
        });
        Array.window(segments, 2).forEach(([left, right]) => {
            assert.notStrictEqual(left.matched, right.matched);
        });
    },
    { arbitrary: { seed: 91 } },
);

it('ranks multi-field items by field weight, cross-field coverage, contiguous bonus, phrases, and negation', () => {
    const items = [
        { id: 'detail-hit', title: 'Config', host: 'example.com', path: '/auth', group: 'Misc' },
        { id: 'title-hit', title: 'Auth Service', host: 'example.com', path: '/home', group: 'Core' },
        { id: 'cross-field', title: 'Open issues', host: 'github.com', path: '/org/repo', group: 'Work' },
        { id: 'contiguous', title: 'GitHub Issues', host: 'docs.example.com', path: '/guide', group: 'Docs' },
        { id: 'gapped', title: 'GitHub Open Tracking Issues', host: 'example.com', path: '/all', group: 'Work' },
        { id: 'draft', title: 'GitHub Issues Draft', host: 'github.com', path: '/draft', group: 'Work' },
    ];
    const indexed = Query.default.fields(items, {
        fields: {
            title: { value: (item) => item.title, weight: 3 },
            host: { value: (item) => item.host, weight: 2 },
            group: { value: (item) => item.group, weight: 1.5 },
            path: { value: (item) => item.path, weight: 1 },
        },
    });

    assert.deepStrictEqual(
        indexed.rank('auth').map(({ id }) => id),
        ['title-hit', 'detail-hit'],
    );
    assert.deepStrictEqual(
        indexed.rank('github issues -draft').map(({ id }) => id),
        ['contiguous', 'gapped', 'cross-field'],
    );
    const cross = Option.getOrThrow(Array.findFirst(indexed.matches('github issues -draft'), ({ item }) => item.id === 'cross-field'));
    assert.deepStrictEqual(cross.spans, {
        title: [[5, 11]],
        host: [[0, 6]],
        group: [],
        path: [],
    });
    assert.deepStrictEqual(
        indexed.rank('"github issues" -draft').map(({ id }) => id),
        ['contiguous'],
    );
});

it('preserves deterministic prior and input-order MRU tiebreaking over alphabetical order', () => {
    const items = [
        { id: 'mru-z', title: 'Zebra Docs', host: 'github.com', recency: 300 },
        { id: 'mru-a', title: 'Alpha Docs', host: 'github.com', recency: 100 },
        { id: 'mru-m', title: 'Middle Docs', host: 'github.com', recency: 200 },
    ];
    const byInput = Query.default.fields(items, {
        fields: {
            title: { value: (item) => item.title, weight: 3 },
            host: { value: (item) => item.host, weight: 2 },
        },
    });
    assert.deepStrictEqual(
        byInput.rank('').map(({ id }) => id),
        ['mru-z', 'mru-a', 'mru-m'],
    );
    assert.deepStrictEqual(
        byInput.rank('docs').map(({ id }) => id),
        ['mru-z', 'mru-a', 'mru-m'],
    );

    const byPrior = Query.default.fields(items, {
        fields: {
            title: { value: (item) => item.title, weight: 3 },
            host: { value: (item) => item.host, weight: 2 },
        },
        prior: (item) => item.recency,
    });
    assert.deepStrictEqual(
        byPrior.rank('').map(({ id }) => id),
        ['mru-z', 'mru-m', 'mru-a'],
    );
    assert.deepStrictEqual(
        byPrior.rank('docs').map(({ id }) => id),
        ['mru-z', 'mru-m', 'mru-a'],
    );
});

it('evaluates parameterized Grammar scopes, negated/empty-folding filters, custom matchesFilter, and element-indexed array spans', () => {
    const grammar = new Grammar({
        scopes: { pinned: { prefixes: ['/p'] }, audible: { prefixes: ['/a'] } },
        fields: { host: { aliases: ['site'] } },
        flags: { muted: { key: 'is', values: ['muted', 'silent'] } },
    });
    const items = [
        { id: 'one', title: 'cafe\u0301 🚀 launch', host: 'github.com', tags: ['ﬁle', 'misc', '۴۲'], pinned: true, audible: false, muted: true },
        { id: 'two', title: 'cafe\u0301 launch', host: 'gitlab.com', tags: ['docs'], pinned: false, audible: true, muted: false },
    ];
    const indexed = Query.default.fields(items, {
        fields: {
            title: { value: (item) => item.title, weight: 3 },
            host: { value: (item) => item.host, weight: 2 },
            tags: { value: (item) => item.tags, weight: 1 },
        },
        grammar,
        matchesScope: (item, scope) => ({ pinned: item.pinned, audible: item.audible })[scope],
    });

    assert.deepStrictEqual(
        indexed.rank('/p').map(({ id }) => id),
        ['one'],
    );
    assert.deepStrictEqual(
        indexed.rank('/a').map(({ id }) => id),
        ['two'],
    );
    assert.deepStrictEqual(
        indexed.rank('-site:github').map(({ id }) => id),
        ['two'],
    );
    assert.deepStrictEqual(indexed.rank('site:\u0301'), []);
    assert.deepStrictEqual(
        indexed.rank('-site:\u0301').map(({ id }) => id),
        ['one', 'two'],
    );
    const hits = indexed.matches('/p site:github "cafe" file 42');
    assert.strictEqual(hits.length, 1);
    const [firstHit] = hits;
    assertDefined(firstHit);
    assert.deepStrictEqual(firstHit.spans, {
        title: [[0, 5]],
        host: [[0, 6]],
        tags: [[[0, 3]], [], [[0, 2]]],
    });
    assert.deepStrictEqual(indexed.matches('')[0]?.spans.tags, [[], [], []]);

    const customFiltered = Query.default.fields(items, {
        fields: {
            title: { value: (item) => item.title, weight: 3 },
            host: { value: (item) => item.host, weight: 2 },
            tags: { value: (item) => item.tags, weight: 1 },
        },
        grammar,
        matchesFilter: (item, filter) =>
            ({
                muted: item.muted !== filter.negated,
                host: item.host.toLowerCase().includes(filter.value.toLowerCase()) !== filter.negated,
            })[filter.key],
    });
    const flagMatches = customFiltered.matches('is:silent site:github');
    assert.deepStrictEqual(
        flagMatches.map(({ item }) => item.id),
        ['one'],
    );
    assert.deepStrictEqual(flagMatches[0]?.spans.host, [[0, 6]]);
    assert.deepStrictEqual(
        customFiltered.rank('-is:muted').map(({ id }) => id),
        ['two'],
    );
});

it.prop(
    'maintains monotonic scores, rank parity, and valid segment-reconstructing spans for scalar and array fields',
    {
        items: Schema.Array(Schema.Struct({ label: Schema.String, detail: Schema.String, tags: Schema.Array(Schema.String) })),
        query: Schema.String,
    },
    ({ items, query }) => {
        const indexed = Query.default.fields(items, {
            fields: {
                label: { value: (item) => item.label, weight: 3 },
                detail: { value: (item) => item.detail, weight: 1.5 },
                tags: { value: (item) => item.tags, weight: 1 },
            },
        });
        const matches = indexed.matches(query);
        assert.deepStrictEqual(
            indexed.rank(query),
            matches.map(({ item }) => item),
        );
        Array.window(matches, 2).forEach(([left, right]) => {
            assert.isTrue(left.score >= right.score);
        });
        matches.forEach(({ item, spans }) => {
            assert.strictEqual(
                Query.segments(item.label, spans.label)
                    .map((segment) => segment.text)
                    .join(''),
                item.label,
            );
            assert.strictEqual(
                Query.segments(item.detail, spans.detail)
                    .map((segment) => segment.text)
                    .join(''),
                item.detail,
            );
            assert.strictEqual(spans.tags.length, item.tags.length);
            Array.zip(item.tags, spans.tags).forEach(([tag, tagSpans]) => {
                assert.strictEqual(
                    Query.segments(tag, tagSpans)
                        .map((segment) => segment.text)
                        .join(''),
                    tag,
                );
            });
        });
    },
    { arbitrary: { seed: 137 } },
);
