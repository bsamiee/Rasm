import { assert, it } from '@effect/vitest';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, ErrorReporter, Option, Schema } from 'effect';
import { TestSchema } from 'effect/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    {
        name: 'missing with no candidates and no query',
        input: { subject: 'document' },
        expected: 'No document',
    },
    {
        name: 'ambiguous with no candidates and blank query',
        input: { reason: { _tag: 'Ambiguous' } as const, subject: 'document', query: Option.some('   ') },
        expected: 'Multiple document',
    },
    {
        name: 'missing with query and no candidates',
        input: { subject: 'document', query: Option.some('report') },
        expected: 'No document matching report',
    },
    {
        name: 'missing with query and near matches truncated past 8',
        input: {
            subject: 'file',
            query: Option.some('item'),
            candidates: Array.makeBy(10, (i) => `item-${i}`),
        },
        expected: 'No file matching item, nearest: item-0, item-1, item-2, item-3, item-4, item-5, item-6, item-7, and 2 more',
    },
    {
        name: 'missing with query, no near matches, and <= 8 candidates lists all candidates',
        input: { subject: 'file', query: Option.some('zzz'), candidates: ['alpha', 'beta'] },
        expected: 'No file matching zzz, candidates: alpha and beta',
    },
    {
        name: 'missing with query, no near matches, and > 8 candidates summarizes count',
        input: {
            subject: 'file',
            query: Option.some('zzz'),
            candidates: Array.makeBy(9, (i) => `alpha-${i}`),
        },
        expected: 'No file matching zzz, none of 9 candidates is near',
    },
    {
        name: 'ambiguous without query lists candidates and truncates past 100',
        input: {
            reason: { _tag: 'Ambiguous' } as const,
            subject: 'entry',
            candidates: Array.makeBy(102, (i) => `entry-${i}`),
        },
        expected: `Multiple entry, candidates: ${Array.makeBy(100, (i) => `entry-${i}`).join(', ')}, and 2 more`,
    },
])('formats SearchError message for $name', ({ input, expected }) => {
    assert.strictEqual(SearchError.of(input).message, expected);
});

it.effect(
    'round-trips SearchError.Stated while deriving message on decode',
    Effect.fnUntraced(function* () {
        const asserts = new TestSchema.Asserts(SearchError.Stated);
        const encoded = {
            _tag: 'SearchError' as const,
            reason: { _tag: 'Missing' as const },
            subject: 'layer',
            query: 'back',
            candidates: ['background', 'foreground'],
        };
        const decoded = yield* Schema.decodeEffect(SearchError.Stated)(encoded);
        assert.strictEqual(decoded.message, 'No layer matching back, nearest: background');
        yield* asserts.encoding().succeedEffect(decoded, encoded);
    }),
);

it.effect(
    'SearchError.single succeeds on unique equivalent match and fails Missing or Ambiguous otherwise',
    Effect.fnUntraced(function* () {
        const items = [
            { id: 1, names: ['Café', 'Coffee'] as const },
            { id: 2, names: ['Tea'] as const },
            { id: 3, names: ['Café'] as const },
        ];
        const found = yield* SearchError.single(items, { subject: 'drink', query: Option.some('coffee'), names: (item) => item.names });
        assert.strictEqual(found.id, 1);

        const ambiguous = yield* Effect.flip(SearchError.single(items, { subject: 'drink', query: Option.some('cafe'), names: (item) => item.names }));
        assert.strictEqual(ambiguous.reason._tag, 'Ambiguous');
        assert.deepStrictEqual(ambiguous.candidates, ['Café', 'Café']);

        const missing = yield* Effect.flip(SearchError.single(items, { subject: 'drink', query: Option.some('juice'), names: (item) => item.names }));
        assert.strictEqual(missing.reason._tag, 'Missing');
        assert.deepStrictEqual(missing.candidates, ['Café', 'Tea']);

        const sole = yield* SearchError.single([{ id: 9, names: ['Only'] as const }], { subject: 'drink', names: (item) => item.names });
        assert.strictEqual(sole.id, 9);

        const empty = yield* Effect.flip(SearchError.single([], { subject: 'drink', names: (item: { readonly names: readonly [string] }) => item.names }));
        assert.strictEqual(empty.reason._tag, 'Missing');
        assert.deepStrictEqual(empty.candidates, []);
    }),
);

it('exposes ErrorReporter severity, ignore, and attributes with optional query', () => {
    const withQuery = SearchError.of({ subject: 'file', query: Option.some('foo'), candidates: ['bar', 'baz'] });
    assert.strictEqual(withQuery[ErrorReporter.severity], 'Info');
    assert.isTrue(withQuery[ErrorReporter.ignore]);
    assert.deepStrictEqual<Readonly<Record<string, unknown>>>(withQuery[ErrorReporter.attributes], {
        subject: 'file',
        reason: 'Missing',
        query: 'foo',
        candidateCount: 2,
    });

    const withoutQuery = SearchError.of({ subject: 'file', candidates: ['bar'] });
    assert.deepStrictEqual<Readonly<Record<string, unknown>>>(withoutQuery[ErrorReporter.attributes], {
        subject: 'file',
        reason: 'Missing',
        candidateCount: 1,
    });
});
