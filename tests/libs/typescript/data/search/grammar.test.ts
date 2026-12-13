import { assert, it } from '@effect/vitest';
import { Grammar } from '@rasm/search/grammar';
import { Array, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const grammar = new Grammar({
    scopes: {
        active: { prefixes: ['/a', ':active'] },
        pinned: { prefixes: ['/p'] },
        recent: { prefixes: ['/r'] },
    },
    fields: {
        host: { aliases: ['site', 'domain'] },
        group: { aliases: ['g'] },
    },
    flags: {
        muted: { key: 'is', values: ['muted', 'silent'] },
        pinned: { key: 'is', values: ['pinned'] },
        state: { key: 'state', values: ['open', 'closed'] },
        tag: { key: 'tag' },
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

it('parses scopes, field aliases, shared-key flags, negations, phrases, and exact UTF-16 spans', () => {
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

it('deduplicates scopes, drops empty quotes from sourceSpans, and falls through on unknown keys or disallowed flag values', () => {
    const input = '/p :active /p is:unknown state:open https://example.com/p host: - "" -"" "unclosed phrase';
    const parsed = grammar.parse(input);
    assert.deepStrictEqual(parsed.scopes, ['pinned', 'active']);
    assert.deepStrictEqual(parsed.filters, [{ key: 'state', value: 'open', negated: false }]);
    assert.deepStrictEqual(parsed.phrases, ['unclosed phrase']);
    assert.deepStrictEqual(parsed.terms, ['is:unknown', 'https://example.com/p', 'host:', '-']);
    assert.deepStrictEqual(parsed.negated, []);
    assert.strictEqual(parsed.sourceSpans.filter(({ _tag }) => _tag === 'Scope').length, 3);
    assert.deepStrictEqual(
        parsed.sourceSpans.map(({ span: [start, end] }) => input.slice(start, end)),
        ['/p', ':active', '/p', 'is:unknown', 'state:open', 'https://example.com/p', 'host:', '-', '"unclosed phrase'],
    );
    assert.deepStrictEqual(grammar.parse('"" -""').sourceSpans, []);
});

it.prop(
    'produces strictly ordered, non-overlapping, in-bounds UTF-16 sourceSpans for any input',
    { input: Schema.String },
    ({ input }) => {
        const parsed = grammar.parse(input);
        parsed.sourceSpans.forEach(({ span: [start, end] }) => {
            assert.isTrue(start >= 0 && start < end && end <= input.length);
            const slice = input.slice(start, end);
            assert.strictEqual(slice.trim(), slice);
        });
        Array.window(parsed.sourceSpans, 2).forEach(([left, right]) => {
            assert.isTrue(left.span[1] <= right.span[0]);
        });
        const emptyParsed = Grammar.empty.parse(input);
        assert.deepStrictEqual(emptyParsed.scopes, []);
        assert.deepStrictEqual(emptyParsed.filters, []);
    },
    { arbitrary: { seed: 2026 } },
);
