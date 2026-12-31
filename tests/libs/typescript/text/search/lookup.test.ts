import { assert, it } from '@effect/vitest';
import { lookup } from '@rasm/search/lookup';
import { SearchMatcher } from '@rasm/search/matcher';
import { type Array, Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const drinks: readonly { readonly id: number; readonly names: Array.NonEmptyReadonlyArray<string> }[] = [
    { id: 1, names: ['Café', 'Coffee'] },
    { id: 2, names: ['Tea'] },
    { id: 3, names: ['Café'] },
];

const files: typeof drinks = [
    { id: 4, names: ['get_file'] },
    { id: 5, names: ['getfile'] },
];

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { candidates: drinks, name: 'coffee', id: 1, rule: 'any of its names' },
    { candidates: drinks.slice(1, 2), name: undefined, id: 2, rule: 'no name asked for' },
    { candidates: files, name: 'getfile', id: 5, rule: 'its exact name over an equal one' },
])(
    'finds the one candidate of $name by $rule',
    Effect.fnUntraced(function* ({ candidates, name, id }) {
        const candidate = yield* lookup(candidates, { subject: 'drink', name, names: ({ names }) => names });
        assert.strictEqual(candidate.id, id);
    }),
);

it.effect(
    'compares names as the matcher of the caller does',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(lookup(drinks.slice(0, 2), { subject: 'drink', name: 'cafe', names: ({ names }) => names, matcher: new SearchMatcher({ sensitivity: 'variant' }) }));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query: 'cafe' });
    }),
);

it.effect.each([
    { candidates: drinks, name: 'cafe', reason: 'Ambiguous' as const, names: ['Café', 'Café'] },
    { candidates: drinks, name: 'juice', reason: 'Missing' as const, names: ['Café', 'Tea'] },
    { candidates: drinks, name: undefined, reason: 'Ambiguous' as const, names: ['Café', 'Tea', 'Café'] },
    { candidates: [], name: undefined, reason: 'Missing' as const, names: [] },
])(
    'refuses $name as $reason, naming $names',
    Effect.fnUntraced(function* ({ candidates, name, reason, names: candidateNames }) {
        const failure = yield* Effect.flip(lookup(candidates, { subject: 'drink', name, names: ({ names }) => names }));
        assert.deepInclude(failure, { reason: { _tag: reason }, candidates: candidateNames });
    }),
);
