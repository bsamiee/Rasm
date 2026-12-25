import { assert, it } from '@effect/vitest';
import { Grammar } from '@rasm/search/grammar';
import { Arbitrary, Array, Order, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const grammar = new Grammar({
    scopes: { active: { tokens: ['/a', ':active'] }, pinned: { tokens: ['/p'] }, recent: { tokens: ['/r'] } },
    fields: { host: { aliases: ['site', 'domain'] }, group: { aliases: ['g'] } },
    flags: { muted: { key: 'is', values: ['muted', 'silent'] }, pinned: { key: 'is', values: ['pinned'] }, state: { key: 'state', values: ['open', 'closed'] }, tag: { key: 'tag' } },
});

// --- [TESTS] ---------------------------------------------------------------------------

it('sorts tokens into scopes, filters, negations, phrases, and terms, each with its UTF-16 span', () => {
    const samples = [
        ['Term', '🚀', ''],
        ['Scope', '/A'],
        ['Filter', 'site:github.com'],
        ['Filter', String.raw`-g:"Work \"Ops\""`],
        ['Filter', 'g:"Adjacent group"', ''],
        ['Filter', 'is:silent'],
        ['Filter', '-is:pinned'],
        ['Filter', 'tag:v2'],
        ['Phrase', '"exact phrase"'],
        ['Negated', '-"bad idea"'],
        ['Negated', '-draft'],
        ['Term', '--keep'],
        ['Term', 'search'],
    ] as const;
    const input = samples.map(([, token, gap = ' ']) => gap + token).join('');
    const { tokens, ...parsed } = grammar.parse(input);
    assert.deepStrictEqual(parsed, {
        scopes: ['active'],
        filters: [
            { key: 'host', value: 'github.com', negated: false },
            { key: 'group', value: 'Work "Ops"', negated: true },
            { key: 'group', value: 'Adjacent group', negated: false },
            { key: 'muted', value: 'silent', negated: false },
            { key: 'pinned', value: 'pinned', negated: true },
            { key: 'tag', value: 'v2', negated: false },
        ],
        negated: ['bad idea', 'draft'],
        phrases: ['exact phrase'],
        terms: ['🚀', '--keep', 'search'],
        freeText: '🚀 exact phrase --keep search',
    });
    const [, expected] = Array.mapAccum(samples, 0, (offset, [_tag, token, gap = ' ']) => {
        const span = [offset + gap.length, offset + gap.length + token.length] as const;
        return [span[1], { _tag, span }];
    });
    assert.deepStrictEqual(
        tokens.map(({ _tag, span }) => ({ _tag, span })),
        expected,
    );
});

it('names a repeated scope once, drops empty quotes, and reads unknown keys and flag values as terms', () => {
    const input = '/p :active /p is:unknown state:open https://example.com/p host: - "" -"" "unclosed phrase';
    const { tokens, ...parsed } = grammar.parse(input);
    assert.deepStrictEqual(parsed, { scopes: ['pinned', 'active'], filters: [{ key: 'state', value: 'open', negated: false }], phrases: ['unclosed phrase'], terms: ['is:unknown', 'https://example.com/p', 'host:', '-'], negated: [], freeText: 'is:unknown https://example.com/p host: - unclosed phrase' });
    assert.deepStrictEqual(
        tokens.map(({ span: [start, end] }) => input.slice(start, end)),
        ['/p', ':active', '/p', 'is:unknown', 'state:open', 'https://example.com/p', 'host:', '-', '"unclosed phrase'],
    );
    assert.deepStrictEqual(
        ['"" -""', '"\\'].flatMap((text) => grammar.parse(text).tokens),
        [],
    );
});

it('reads prefixes and keys as terms when the grammar declares none', () => {
    const { scopes, filters, terms, negated } = new Grammar({}).parse('/p host:x -site:y');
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
        const spans = grammar.parse(input).tokens.map(({ span }) => span);
        const edges = [0, ...spans.flat(), input.length];
        const between = Array.chunksOf(edges, 2).map(([from, to]) => input.slice(from, to));
        assert.deepStrictEqual(edges, Array.sort(edges, Order.Number));
        assert.match(between.join(''), /^[\s"\-]*(?:"\\)?$/v);
        assert.deepStrictEqual(
            spans.map(([start, end]) => input.slice(start, end)).filter((token) => /^\s/v.test(token)),
            [],
        );
    },
);
