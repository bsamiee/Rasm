import { assert, it } from '@effect/vitest';
import { Grammar } from '@rasm/search/grammar';
import { Arbitrary, Array, Order, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const grammar = new Grammar({
    scopes: { active: { prefixes: ['/a', ':active'] }, pinned: { prefixes: ['/p'] }, recent: { prefixes: ['/r'] } },
    fields: { host: { aliases: ['site', 'domain'] }, group: { aliases: ['g'] } },
    flags: { muted: { key: 'is', values: ['muted', 'silent'] }, pinned: { key: 'is', values: ['pinned'] }, state: { key: 'state', values: ['open', 'closed'] }, tag: { key: 'tag' } },
});

// --- [TESTS] ---------------------------------------------------------------------------

it('sorts tokens into scopes, filters, negations, phrases, and terms, each with its UTF-16 span', () => {
    const input = String.raw`🚀 /A site:github.com -g:"Work \"Ops\""g:"Adjacent group" is:silent -is:pinned tag:v2 "exact phrase" -"bad idea" -draft --keep search`;
    const parsed = grammar.parse(input);
    assert.deepStrictEqual(parsed.scopes, ['active']);
    assert.deepStrictEqual(parsed.filters, [
        { key: 'host', value: 'github.com', negated: false },
        { key: 'group', value: 'Work "Ops"', negated: true },
        { key: 'group', value: 'Adjacent group', negated: false },
        { key: 'muted', value: 'silent', negated: false },
        { key: 'pinned', value: 'pinned', negated: true },
        { key: 'tag', value: 'v2', negated: false },
    ]);
    assert.deepStrictEqual(parsed.negated, ['bad idea', 'draft']);
    assert.deepStrictEqual(parsed.phrases, ['exact phrase']);
    assert.deepStrictEqual(parsed.terms, ['🚀', '--keep', 'search']);
    assert.strictEqual(parsed.freeText, '🚀 exact phrase --keep search');
    assert.deepStrictEqual(
        parsed.sourceSpans.map(({ _tag, span: [start, end] }) => ({ _tag, slice: input.slice(start, end) })),
        [
            { _tag: 'Term', slice: '🚀' },
            { _tag: 'Scope', slice: '/A' },
            { _tag: 'Filter', slice: 'site:github.com' },
            { _tag: 'Filter', slice: String.raw`-g:"Work \"Ops\""` },
            { _tag: 'Filter', slice: 'g:"Adjacent group"' },
            { _tag: 'Filter', slice: 'is:silent' },
            { _tag: 'Filter', slice: '-is:pinned' },
            { _tag: 'Filter', slice: 'tag:v2' },
            { _tag: 'Phrase', slice: '"exact phrase"' },
            { _tag: 'Negated', slice: '-"bad idea"' },
            { _tag: 'Negated', slice: '-draft' },
            { _tag: 'Term', slice: '--keep' },
            { _tag: 'Term', slice: 'search' },
        ],
    );
});

it('names a repeated scope once, drops empty quotes, and reads unknown keys and flag values as terms', () => {
    const input = '/p :active /p is:unknown state:open https://example.com/p host: - "" -"" "unclosed phrase';
    const parsed = grammar.parse(input);
    assert.deepStrictEqual(parsed.scopes, ['pinned', 'active']);
    assert.deepStrictEqual(parsed.filters, [{ key: 'state', value: 'open', negated: false }]);
    assert.deepStrictEqual(parsed.phrases, ['unclosed phrase']);
    assert.deepStrictEqual(parsed.terms, ['is:unknown', 'https://example.com/p', 'host:', '-']);
    assert.deepStrictEqual(parsed.negated, []);
    assert.deepStrictEqual(
        parsed.sourceSpans.map(({ span: [start, end] }) => input.slice(start, end)),
        ['/p', ':active', '/p', 'is:unknown', 'state:open', 'https://example.com/p', 'host:', '-', '"unclosed phrase'],
    );
    assert.deepStrictEqual(grammar.parse('"" -""').sourceSpans, []);
});

it('reads prefixes and keys as terms when the grammar declares none', () => {
    const { scopes, filters, terms, negated } = Grammar.empty.parse('/p host:x -site:y');
    assert.deepStrictEqual({ scopes, filters, terms, negated }, { scopes: [], filters: [], terms: ['/p', 'host:x'], negated: ['site:y'] });
});

it.prop(
    'spans every token in order and leaves only blanks, empty quotes, and their dashes between spans',
    {
        input: Arbitrary.schema(Schema.Union([Schema.Literals(['"', '\\', ':', '-', ' ', '\n', '/p', 'is:', 'is:muted', 'host:', 'word', '🚀']), Schema.String])).pipe(
            Arbitrary.array,
            Arbitrary.map((parts) => parts.join('')),
        ),
    },
    ({ input }) => {
        const spans = grammar.parse(input).sourceSpans.map(({ span }) => span);
        const edges = [0, ...spans.flat(), input.length];
        const between = Array.chunksOf(edges, 2).map(([from, to]) => input.slice(from, to));
        assert.deepStrictEqual(edges, Array.sort(edges, Order.Number));
        assert.match(between.join(''), /^[\s"\-]*$/v);
        assert.isTrue(spans.every(([start, end]) => /^\S/v.test(input.slice(start, end))));
    },
);
