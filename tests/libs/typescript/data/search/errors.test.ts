import { assert, it } from '@effect/vitest';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const drinks = [
    { id: 1, names: ['Café', 'Coffee'] as const },
    { id: 2, names: ['Tea'] as const },
    { id: 3, names: ['Café'] as const },
];

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { query: '   ', candidates: [], message: 'No file' },
    { query: 'item', candidates: Array.makeBy(10, (index) => `item-${index}`), message: 'No file matching item, nearest: item-0, item-1, item-2, item-3, item-4, item-5, item-6, item-7, and 2 more' },
    { query: 'zzz', candidates: Array.makeBy(8, (index) => `alpha-${index}`), message: 'No file matching zzz, candidates: alpha-0, alpha-1, alpha-2, alpha-3, alpha-4, alpha-5, alpha-6, and alpha-7' },
    { query: 'zzz', candidates: Array.makeBy(9, (index) => `alpha-${index}`), message: 'No file matching zzz, none of 9 candidates is near' },
])('words a refused query as $message', ({ query, candidates, message }) => {
    assert.strictEqual(SearchError.of({ subject: 'file', query: Option.some(query), candidates }).message, message);
});

it('lists a hundred candidates and counts the others when there was no query', () => {
    const names = Array.makeBy(102, (index) => `entry-${index}`);
    assert.strictEqual(SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: 'entry', candidates: names }).message, `Multiple entry, candidates: ${names.slice(0, 100).join(', ')}, and 2 more`);
});

it('words an error stated without a message as it decodes', () => {
    const error = Schema.decodeSync(SearchError.Stated)({ _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: 'layer', query: 'back', candidates: ['background', 'foreground'] });
    assert.instanceOf(error, SearchError);
    assert.strictEqual(error.message, 'No layer matching back, nearest: background');
});

it.effect.each([
    { candidates: drinks, query: Option.some('coffee'), id: 1 },
    { candidates: drinks.slice(1, 2), query: Option.none(), id: 2 },
])(
    'finds the one candidate left by $query',
    Effect.fnUntraced(function* ({ candidates, query, id }) {
        const found = yield* SearchError.single(candidates, { subject: 'drink', query, names: ({ names }) => names });
        assert.strictEqual(found.id, id);
    }),
);

it.effect.each([
    { candidates: drinks, query: Option.some('cafe'), reason: 'Ambiguous' as const, named: ['Café', 'Café'] },
    { candidates: drinks, query: Option.some('juice'), reason: 'Missing' as const, named: ['Café', 'Tea'] },
    { candidates: drinks, query: Option.none(), reason: 'Ambiguous' as const, named: ['Café', 'Tea', 'Café'] },
    { candidates: [], query: Option.none(), reason: 'Missing' as const, named: [] },
])(
    'refuses $query as $reason, naming $named',
    Effect.fnUntraced(function* ({ candidates, query, reason, named }) {
        const failure = yield* Effect.flip(SearchError.single(candidates, { subject: 'drink', query, names: ({ names }) => names }));
        assert.deepInclude(failure, { reason: { _tag: reason }, candidates: named });
    }),
);
