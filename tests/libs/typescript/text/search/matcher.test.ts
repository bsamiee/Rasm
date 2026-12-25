import { assert, it } from '@effect/vitest';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Option, Order, Record, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Word = Schema.Literals(['kilo', 'fjord', 'brick', 'waltz', 'nymph']);
const Words = Schema.Array(Word);

// --- [FIXTURES] ------------------------------------------------------------------------

const rankNames = SearchMatcher.default.rank({ fields: { name: { value: (name: string) => name } } });
const rankTabs = SearchMatcher.default.rank({
    fields: { title: { value: ({ title }: (typeof tabs)[number]) => title, weight: 3 }, host: { aliases: ['site'], value: ({ host }) => host, weight: 2 }, tags: { value: ({ tags }) => tags } },
    grammar: { scopes: { pinned: { prefixes: ['/p'], matches: ({ pinned }) => pinned } }, flags: { muted: { key: 'is', values: ['muted', 'silent'], matches: ({ muted }) => muted } } },
});
const tabs = [
    { id: 'launch', title: 'cafe\u{301} 🚀 launch', host: 'github.com', tags: ['ﬁle', 'misc', '۴۲'], pinned: true, muted: true },
    { id: 'review', title: 'cafe\u{301} review', host: 'gitlab.com', tags: ['docs'], pinned: false, muted: false },
];

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { options: {}, left: 'Café!', right: 'cafe', equal: true },
    { options: { sensitivity: 'variant' as const }, left: 'café', right: 'cafe', equal: false },
    { options: { locales: 'tr' }, left: 'I', right: 'ı', equal: true },
])('holds $left equal to $right under $options: $equal', ({ options, left, right, equal }) => {
    assert.strictEqual(new SearchMatcher(options).equivalence(left, right), equal);
});

it.each([
    { phrase: 'quick brown', text: 'The quick, brown fox', found: true },
    { phrase: 'quick fox', text: 'The quick brown fox', found: false },
    { phrase: 'brown quick', text: 'The quick brown fox', found: false },
    { phrase: 'row', text: 'brown', found: false },
    { phrase: '   !!!  ', text: 'anything', found: false },
    { phrase: 'café au lait', text: 'CAFE AU LAIT', found: true },
])('finds the whole words of $phrase side by side in $text: $found', ({ phrase, text, found }) => {
    assert.strictEqual(SearchMatcher.default.containsWords(phrase)(text), found);
});

it.each([
    { query: 'file', ids: ['ligature'] },
    { query: '--كتاب ٤٢', ids: ['arabic'] },
    { query: '[USD]+(100)?', ids: ['regex'] },
    { query: 'beta alpha', ids: ['multi'] },
])('ranks $ids for $query, each item once however many of its names match', ({ query, ids }) => {
    const rank = SearchMatcher.default.rank({ fields: { names: { value: ({ names }: { readonly names: readonly string[] }) => names } } });
    const items = [
        { id: 'ligature', names: ['ﬁle manager', 'file tools'] },
        { id: 'arabic', names: ['كِتَابٌ صفحه ۴۲'] },
        { id: 'regex', names: ['price [USD]+(100)?'] },
        { id: 'multi', names: ['alpha beta gamma delta'] },
    ];
    assert.deepStrictEqual(
        rank(items, query).map(({ item }) => item),
        items.filter(({ id }) => ids.includes(id)),
    );
});

it.each([
    { query: 'alpha beta gamma delta', names: ['gamma delta beta alpha', 'alpha beta gamma', 'alpha beta gamma delta'], ranked: ['alpha beta gamma delta', 'gamma delta beta alpha'], rule: 'words in the order asked before the same words in another order' },
    { query: 'pubilsh', names: ['Polish', 'Republish', 'Publish'], ranked: ['Publish', 'Republish'], rule: 'one swapped, missing, added or changed letter in a word' },
    { query: 'draft', names: ['Drift', 'Overdraft', 'Draft'], ranked: ['Draft', 'Overdraft', 'Drift'], rule: 'the word before a word holding it before a misspelling' },
    { query: 'sd', names: ['Save draft', 'Undo', 'SD card'], ranked: ['SD card', 'Save draft'], rule: 'initials after every word match' },
    { query: 'sdraft', names: ['Save draft'], ranked: [], rule: 'nothing for initials joined with a word' },
])('ranks $names for $query as $ranked, $rule', ({ query, names, ranked }) => {
    assert.deepStrictEqual(
        rankNames(names, query).map(({ item }) => item),
        ranked,
    );
});

it.each([
    { rule: 'a word of 2,000 letters', query: 'x'.repeat(2000), names: ['Publish'], found: [] },
    { rule: 'a word of 2,000 letters some name holds', query: 'x'.repeat(2000), names: ['Publish', 'x'.repeat(2001)], found: ['x'.repeat(2001)] },
    { rule: 'letters a sentence repeats, joined by dashes', query: `${'e-'.repeat(10)}q`, names: ['Returns the element whose reference the reader selected, or every element between the references where the event started and ended'], found: [] },
    { rule: 'the word the engine marks a quote with', query: 'eexxaacctt', names: ['Publish'], found: [] },
])('answers $rule within a second', { timeout: 1000 }, ({ query, names, found }) => {
    assert.deepStrictEqual(
        rankNames(names, query).map(({ item }) => item),
        found,
    );
});

it('reads no initials of a field that opts out', () => {
    const rank = SearchMatcher.default.rank({ fields: { path: { value: (path: string) => path, initials: false } } });
    assert.deepStrictEqual(rank(['/save/draft'], 'sd'), []);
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
    {
        query: 'éd',
        name: 'e\u0301cran 🚀 doré',
        ranges: [
            [0, 2],
            [10, 11],
        ],
    },
    {
        query: '保草',
        name: '保存草稿',
        ranges: [
            [0, 1],
            [2, 3],
        ],
    },
] as const)('highlights $query in $name at UTF-16 ranges of whole graphemes', ({ query, name, ranges }) => {
    assert.deepStrictEqual(
        rankNames(['Zzz', name], query).map((found) => [found.item, found.ranges('name')]),
        [[name, [...ranges]]],
    );
});

it.each(['', '   ', '--'])('returns every item in its given order for the blank query %j', (query) => {
    const items = [{ names: ['Zeta'] }, { names: [] }, { names: ['Alpha'] }];
    const rank = SearchMatcher.default.rank({ fields: { names: { value: ({ names }: { readonly names: readonly string[] }) => names } } });
    assert.deepStrictEqual(
        rank(items, query).map(({ item, ranges }) => [item, ranges('names')]),
        items.map((item) => [item, []]),
    );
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
    assert.deepStrictEqual(SearchMatcher.segments(text, ranges), expected);
});

it.prop('marks exactly the code units some range covers, in alternating segments', { text: Schema.String, ranges: Schema.Array(Schema.Tuple([Schema.Int, Schema.Int])) }, ({ text, ranges }) => {
    const spans = ranges.map(([start, end]) => [start % (text.length + 2), end % (text.length + 2)] as const);
    const segments = SearchMatcher.segments(text, spans);
    assert.strictEqual(segments.map((segment) => segment.text).join(''), text);
    assert.deepStrictEqual(
        segments.flatMap((segment) => segment.text.split('').map(() => segment.matched)),
        text.split('').map((_, at) => spans.some(([start, end]) => start <= at && at < end)),
    );
    assert.deepStrictEqual(segments.map(Struct.get('matched')), Array.dedupeAdjacent(segments.filter((segment) => segment.text.length > 0).map(Struct.get('matched'))));
});

it.each([
    { query: 'auth', ids: ['title', 'path'], rule: 'a heavier field before a closer match in a lighter one' },
    { query: 'github issues', ids: ['adjacent', 'apart', 'across'], rule: 'terms in one field, closest first, before terms across fields' },
    { query: 'github issues -tracking', ids: ['adjacent', 'across'], rule: 'nothing holding a negated term' },
    { query: '"github issues"', ids: ['adjacent'], rule: 'a phrase only where its words are adjacent' },
])('ranks $query over weighted fields as $ids, $rule', ({ query, ids }) => {
    const pages = [
        { id: 'path', title: 'Config', host: 'example.com', path: 'auth' },
        { id: 'title', title: 'Team Auth Service', host: 'example.com', path: '/home' },
        { id: 'across', title: 'Open issues', host: 'github.com', path: '/org/repo' },
        { id: 'apart', title: 'GitHub Open Tracking Issues', host: 'example.com', path: '/all' },
        { id: 'adjacent', title: 'GitHub Issues', host: 'docs.example.com', path: '/guide' },
    ];
    const rank = SearchMatcher.default.rank({ fields: { title: { value: ({ title }: (typeof pages)[number]) => title, weight: 3 }, host: { value: ({ host }) => host, weight: 2 }, path: { value: ({ path }) => path } }, grammar: {} });
    assert.deepStrictEqual(
        rank(pages, query).map(({ item }) => item.id),
        ids,
    );
});

it.each(
    Array.cartesianWith(
        ['', 'docs'],
        [
            { order: 'the given order', prior: undefined, ids: ['zebra', 'alpha', 'middle'] },
            { order: 'the larger prior', prior: ({ visits }: { readonly visits: number }) => visits, ids: ['middle', 'zebra', 'alpha'] },
        ],
        (query, tie) => ({ ...tie, query }),
    ),
)('breaks ties between equal scores for $query by $order', ({ prior, query, ids }) => {
    const pages = [
        { id: 'zebra', title: 'Zebra Docs', visits: 200 },
        { id: 'alpha', title: 'Alpha Docs', visits: 100 },
        { id: 'middle', title: 'Middle Docs', visits: 300 },
    ];
    const rank = SearchMatcher.default.rank({ fields: { title: { value: ({ title }: (typeof pages)[number]) => title } }, ...Record.getSomes({ prior: Option.fromUndefinedOr(prior) }) });
    assert.deepStrictEqual(
        rank(pages, query).map(({ item }) => item.id),
        ids,
    );
});

it.each([
    { query: '/p', ids: ['launch'] },
    { query: '-site:github', ids: ['review'] },
    { query: 'site:git', ids: ['launch', 'review'] },
    { query: 'site:\u{301}', ids: [] },
    { query: '-site:\u{301}', ids: ['launch', 'review'] },
    { query: 'is:silent', ids: ['launch'] },
    { query: '-is:muted', ids: ['review'] },
])('filters tabs by the scopes, fields and flags of $query', ({ query, ids }) => {
    assert.deepStrictEqual(
        rankTabs(tabs, query).map(({ item }) => item.id),
        ids,
    );
});

it('highlights terms, phrases, and filter values in UTF-16 ranges of each field and each element of a list', () => {
    assert.deepStrictEqual(
        rankTabs(tabs, '/p site:github "cafe" file 42').map(({ ranges }) => [ranges('title'), ranges('host'), ...[0, 1, 2].map((position) => ranges('tags', position))]),
        [[[[0, 5]], [[0, 6]], [[0, 3]], [], [[0, 2]]]],
    );
});

it('ranks a list that changes between keystrokes by what it holds now', () => {
    const items = ['Save draft', 'Open'];
    assert.deepStrictEqual(
        [items, ['Save', ...items], items].map((held) => rankNames(held, 'save').map(({ item }) => item)),
        [['Save draft'], ['Save', 'Save draft'], ['Save draft']],
    );
});

it.prop('finds every item holding the word, best score first, with the word inside its ranges', { items: Schema.Array(Schema.Struct({ label: Words, tags: Schema.Array(Words) })), word: Word }, ({ items, word }) => {
    const rank = SearchMatcher.default.rank({ fields: { label: { value: ({ label }: (typeof items)[number]) => label.join(' '), weight: 3 }, tags: { value: ({ tags }) => tags.map((tag) => tag.join(' ')) } } });
    const found = rank(items, word);
    const scores = found.map(({ score }) => score);
    const missed = found.flatMap(({ item, ranges }) =>
        [[item.label, ranges('label')] as const, ...item.tags.map((words, position) => [words, ranges('tags', position)] as const)].filter(([words, held]) => {
            const highlighted = held.map(([start, end]) => words.join(' ').slice(start, end));
            return words.includes(word) !== highlighted.length > 0 || highlighted.some((text) => text !== word);
        }),
    );
    assert.sameMembers(
        found.map(({ item }) => item),
        items.filter(({ label, tags }) => [label, ...tags].some((words) => words.includes(word))),
    );
    assert.deepStrictEqual(scores, Array.sort(scores, Order.flip(Order.Number)));
    assert.deepStrictEqual(missed, []);
});

it('reads an item once for every list that holds it', () => {
    const names = ['Curtain Wall', 'Thermal Bridge', 'Steel Column'].map((name) => ({ name }));
    const value = vi.fn<(item: { readonly name: string }) => string>(Struct.get('name'));
    const rank = SearchMatcher.default.rank({ fields: { name: { value } } });
    const found = (items: readonly { readonly name: string }[], query: string) => rank(items, query).map(({ item }) => item.name);
    assert.deepStrictEqual(found(names, 'column'), ['Steel Column']);
    assert.deepStrictEqual(found([{ name: 'Steel Beam' }, ...names.toReversed()], 'steel'), ['Steel Beam', 'Steel Column']);
    assert.deepStrictEqual(
        value.mock.calls.map(([{ name }]) => name),
        ['Curtain Wall', 'Thermal Bridge', 'Steel Column', 'Steel Beam'],
    );
});
