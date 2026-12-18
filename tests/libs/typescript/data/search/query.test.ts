import { assert, it } from '@effect/vitest';
import { Grammar } from '@rasm/search/grammar';
import { Query } from '@rasm/search/query';
import { Array, Option, Order, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Word = Schema.Literals(['kilo', 'fjord', 'brick', 'waltz', 'nymph']);
const Words = Schema.Array(Word);
const tabs = Query.default.fields(
    [
        { id: 'launch', title: 'cafe\u{301} 🚀 launch', host: 'github.com', tags: ['ﬁle', 'misc', '۴۲'], pinned: true },
        { id: 'review', title: 'cafe\u{301} review', host: 'gitlab.com', tags: ['docs'], pinned: false },
    ],
    { fields: { title: { value: ({ title }) => title, weight: 3 }, host: { value: ({ host }) => host, weight: 2 }, tags: { value: ({ tags }) => tags, weight: 1 } }, grammar: new Grammar({ scopes: { pinned: { prefixes: ['/p'] } }, fields: { host: { aliases: ['site'] } } }), matchesScope: ({ pinned }) => pinned },
);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { options: {}, left: 'Café!', right: 'cafe', equal: true },
    { options: { sensitivity: 'variant' as const }, left: 'café', right: 'cafe', equal: false },
    { options: { locales: 'tr' }, left: 'I', right: 'ı', equal: true },
])('holds $left equal to $right under $options: $equal', ({ options, left, right, equal }) => {
    assert.strictEqual(new Query(options).equivalence(left, right), equal);
});

it.each([
    { phrase: 'quick brown', text: 'The quick, brown fox', found: true },
    { phrase: 'quick fox', text: 'The quick brown fox', found: false },
    { phrase: 'brown quick', text: 'The quick brown fox', found: false },
    { phrase: 'row', text: 'brown', found: false },
    { phrase: '   !!!  ', text: 'anything', found: false },
    { phrase: 'café au lait', text: 'CAFE AU LAIT', found: true },
])('finds the whole words of $phrase side by side in $text: $found', ({ phrase, text, found }) => {
    assert.strictEqual(Query.default.containsWords(phrase)(text), found);
});

it.each([
    { query: '   ', ids: ['ligature', 'arabic', 'regex', 'multi'] },
    { query: 'file', ids: ['ligature'] },
    { query: '--كتاب ٤٢', ids: ['arabic'] },
    { query: '[USD]+(100)?', ids: ['regex'] },
    { query: 'beta alpha', ids: ['multi'] },
])('ranks $ids for $query, each item once however many of its names match', ({ query, ids }) => {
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

it('ranks words in the order asked first and finds other orders of more words than it permutes', () => {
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
] as const)('highlights $query in $name at UTF-16 ranges of whole graphemes', ({ query, name, ranges }) => {
    assert.deepStrictEqual(Query.default.index(['unrelated', name], Array.of).matches(query), [{ item: name, name: Option.some(name), ranges: [...ranges] }]);
});

it.each(['', '   '])('returns every candidate in its given order for the blank query %j', (query) => {
    const first = { id: 'first', names: ['Zeta'] };
    const second = { id: 'second', names: [] };
    const third = { id: 'third', names: ['Alpha'] };
    assert.deepStrictEqual(Query.default.index([first, second, third], ({ names }) => names).matches(query), [
        { item: first, name: Option.some('Zeta'), ranges: [] },
        { item: second, name: Option.none(), ranges: [] },
        { item: third, name: Option.some('Alpha'), ranges: [] },
    ]);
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
])('splits $text at the ranges $ranges, clamped to the text and merged where they touch', ({ text, ranges, expected }) => {
    assert.deepStrictEqual(Query.segments(text, ranges), expected);
});

it.prop('marks exactly the code units some range covers, in alternating segments', { text: Schema.String, ranges: Schema.Array(Schema.Tuple([Schema.Int, Schema.Int])) }, ({ text, ranges }) => {
    const spans = ranges.map(([start, end]) => [start % (text.length + 2), end % (text.length + 2)] as const);
    const segments = Query.segments(text, spans);
    assert.strictEqual(segments.map((segment) => segment.text).join(''), text);
    assert.deepStrictEqual(
        segments.flatMap((segment) => segment.text.split('').map(() => segment.matched)),
        text.split('').map((_, at) => spans.some(([start, end]) => start <= at && at < end)),
    );
    assert.deepStrictEqual(
        segments.map(({ matched }) => matched),
        Array.dedupeAdjacent(segments.map(({ matched }) => matched)),
    );
});

it.each([
    { query: 'auth', ids: ['title', 'path'], rule: 'a heavier field first' },
    { query: 'github issues', ids: ['adjacent', 'apart', 'across'], rule: 'terms in one field, closest first, before terms across fields' },
    { query: 'github issues -tracking', ids: ['adjacent', 'across'], rule: 'nothing holding a negated term' },
    { query: '"github issues"', ids: ['adjacent'], rule: 'a phrase only where its words are adjacent' },
])('ranks $query over weighted fields as $ids, $rule', ({ query, ids }) => {
    const pages = [
        { id: 'path', title: 'Config', host: 'example.com', path: '/auth' },
        { id: 'title', title: 'Auth Service', host: 'example.com', path: '/home' },
        { id: 'across', title: 'Open issues', host: 'github.com', path: '/org/repo' },
        { id: 'apart', title: 'GitHub Open Tracking Issues', host: 'example.com', path: '/all' },
        { id: 'adjacent', title: 'GitHub Issues', host: 'docs.example.com', path: '/guide' },
    ];
    const index = Query.default.fields(pages, { fields: { title: { value: ({ title }) => title, weight: 3 }, host: { value: ({ host }) => host, weight: 2 }, path: { value: ({ path }) => path, weight: 1 } } });
    assert.deepStrictEqual(
        index.rank(query).map(({ id }) => id),
        ids,
    );
});

it.each([
    { order: 'the given order', prior: undefined, query: '', ids: ['zebra', 'alpha', 'middle'] },
    { order: 'the given order', prior: undefined, query: 'docs', ids: ['zebra', 'alpha', 'middle'] },
    { order: 'the larger prior', prior: ({ visits }: { readonly visits: number }) => visits, query: '', ids: ['middle', 'zebra', 'alpha'] },
    { order: 'the larger prior', prior: ({ visits }: { readonly visits: number }) => visits, query: 'docs', ids: ['middle', 'zebra', 'alpha'] },
])('breaks ties between equal scores for $query by $order', ({ prior, query, ids }) => {
    const pages = [
        { id: 'zebra', title: 'Zebra Docs', visits: 200 },
        { id: 'alpha', title: 'Alpha Docs', visits: 100 },
        { id: 'middle', title: 'Middle Docs', visits: 300 },
    ];
    assert.deepStrictEqual(
        Query.default
            .fields(pages, { fields: { title: { value: ({ title }) => title, weight: 1 } }, prior })
            .rank(query)
            .map(({ id }) => id),
        ids,
    );
});

it.each([
    { query: '/p', ids: ['launch'] },
    { query: '-site:github', ids: ['review'] },
    { query: 'site:git', ids: ['launch', 'review'] },
    { query: 'site:\u{301}', ids: [] },
    { query: '-site:\u{301}', ids: ['launch', 'review'] },
])('filters tabs by the scopes and field filters of $query', ({ query, ids }) => {
    assert.deepStrictEqual(
        tabs.rank(query).map(({ id }) => id),
        ids,
    );
});

it('highlights terms, phrases, and filter values in UTF-16 spans of each field and each element of a list', () => {
    assert.deepStrictEqual(
        tabs.matches('/p site:github "cafe" file 42').map(({ spans }) => spans),
        [{ title: [[0, 5]], host: [[0, 6]], tags: [[[0, 3]], [], [[0, 2]]] }],
    );
});

it('keeps an empty span list for each element of a list no term matched', () => {
    assert.deepStrictEqual(
        tabs.matches('').map(({ spans }) => spans.tags),
        [[[], [], []], [[]]],
    );
});

it.each([
    { query: 'is:silent', ids: ['launch'] },
    { query: '-is:muted', ids: ['review'] },
])('leaves the filter of $query to the matcher of the caller', ({ query, ids }) => {
    const grammar = new Grammar({ flags: { muted: { key: 'is', values: ['muted', 'silent'] } } });
    const index = Query.default.fields(
        [
            { id: 'launch', muted: true },
            { id: 'review', muted: false },
        ],
        { fields: { id: { value: ({ id }) => id, weight: 1 } }, grammar, matchesFilter: ({ muted }, { negated }) => muted !== negated },
    );
    assert.deepStrictEqual(
        index.rank(query).map(({ id }) => id),
        ids,
    );
});

it.prop('finds every item holding the word, best score first, with the word inside its spans', { items: Schema.Array(Schema.Struct({ label: Words, tags: Schema.Array(Words) })), word: Word }, ({ items, word }) => {
    const index = Query.default.fields(items, { fields: { label: { value: ({ label }) => label.join(' '), weight: 3 }, tags: { value: ({ tags }) => tags.map((tag) => tag.join(' ')), weight: 1 } } });
    const matches = index.matches(word);
    const scores = matches.map(({ score }) => score);
    const missed = matches.flatMap(({ item, spans }) =>
        [[item.label, spans.label] as const, ...Array.zip(item.tags, spans.tags)].filter(([words, found]) => {
            const highlighted = found.map(([start, end]) => words.join(' ').slice(start, end));
            return words.includes(word) !== highlighted.length > 0 || !highlighted.every((text) => text === word);
        }),
    );
    assert.sameMembers(
        matches.map(({ item }) => item),
        items.filter(({ label, tags }) => [label, ...tags].some((words) => words.includes(word))),
    );
    assert.deepStrictEqual(
        index.rank(word),
        matches.map(({ item }) => item),
    );
    assert.deepStrictEqual(scores, Array.sort(scores, Order.flip(Order.Number)));
    assert.deepStrictEqual(missed, []);
});
