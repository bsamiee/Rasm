import { assert, it } from '@effect/vitest';
import { assertFailure, assertNone, assertSome } from '@effect/vitest/utils';
import { FindQuery } from '@rasm/web-ui/input/find-query';
import { Array, Option, Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const findSpans = (query: FindQuery, text: string, selection?: readonly { readonly start: number; readonly end: number }[]) => Result.getOrThrow(query.search(text, selection)).spans.map(({ start, end }) => [start, end]);

// --- [SEARCH] --------------------------------------------------------------------------

it.each([
    {
        pattern: 'wall',
        options: [],
        text: 'Wall, drywall and WALLS',
        spans: [
            [0, 4],
            [9, 13],
            [18, 22],
        ],
    },
    { pattern: 'wall', options: ['caseSensitive'], text: 'Wall, drywall and WALLS', spans: [[9, 13]] },
    { pattern: 'wall', options: ['wholeWord'], text: 'Wall, drywall and WALLS', spans: [[0, 4]] },
    { pattern: 'دیوار', options: ['wholeWord'], text: 'دیوار و دیوارها', spans: [[0, 5]] },
    { pattern: 'C++', options: ['wholeWord'], text: 'C++ and C+++', spans: [[0, 3]] },
    { pattern: 'a.c', options: [], text: 'abc a.c', spans: [[4, 7]] },
    {
        pattern: 'a.c',
        options: ['regularExpression'],
        text: 'abc a.c',
        spans: [
            [0, 3],
            [4, 7],
        ],
    },
    { pattern: '', options: [], text: 'abc', spans: [] },
] as const)('finds "$pattern" with [$options] in "$text"', ({ pattern, options, text, spans }) => {
    assert.deepStrictEqual(
        findSpans(FindQuery.empty.update({ pattern, options }), text),
        spans.map((span) => [...span]),
    );
});

it('finds in the selection alone, joined where its parts meet and never half a character', () => {
    const query = FindQuery.empty.update({ pattern: 'o', options: ['inSelection'] });
    assert.deepStrictEqual(
        findSpans(query, 'room 101, door 4', [
            { start: 10, end: 13 },
            { start: 11, end: 14 },
        ]),
        [
            [11, 12],
            [12, 13],
        ],
    );
    assert.deepStrictEqual(findSpans(query, '😀o', [{ start: 1, end: 3 }]), []);
});

it('says what is wrong with an expression', () => {
    const answer = FindQuery.empty.update({ pattern: '(', options: ['regularExpression'] }).search('(');
    assert.isTrue(Result.isFailure(answer));
    assertFailure(
        Result.mapError(answer, (message) => message.includes('(')),
        true,
    );
});

// --- [STEP] ----------------------------------------------------------------------------

it('steps from nothing to the first or last match, and past the end only where it wraps', () => {
    const text = 'wall wall wall';
    const visitMatches = (options: readonly 'wrapAround'[], offsets: readonly number[]) =>
        Array.scan(offsets, FindQuery.empty.update({ pattern: 'wall', options }), (query, offset) => query.step(Result.getOrThrow(query.search(text)), offset))
            .slice(1)
            .map((query) => Result.getOrThrow(query.search(text)).activeIndex);

    assert.deepStrictEqual(visitMatches(['wrapAround'], [1, 1, 1, 1, -1]), [0, 1, 2, 0, 2]);
    assert.deepStrictEqual(visitMatches([], [-1, 1, -1]), [2, 2, 1]);
});

// --- [REPLACE] -------------------------------------------------------------------------

it('replaces one match and goes to the next without finding its own text', () => {
    const query = FindQuery.empty.update({ pattern: 'foo', replacement: 'foofoo', anchor: { offset: 0, skipsEmptyMatch: false } });
    const first = query.replace('foo foo', 'active');
    assertSome(
        Option.map(first, ({ text, count }) => ({ text, count })),
        { text: 'foofoo foo', count: 1 },
    );
    const second = Option.flatMap(first, ({ query: next, text }) => next.replace(text, 'active'));
    assertSome(
        Option.map(second, ({ text }) => text),
        'foofoo foofoo',
    );
    assertNone(FindQuery.empty.update({ pattern: 'foo' }).replace('foo', 'active'));
});

it('replaces all, with the groups of an expression, and moves the selection along', () => {
    const query = FindQuery.empty.update({ pattern: String.raw`(\w)-(?<number>\d+)`, replacement: '$<number>$1 $$ [$&]', options: ['regularExpression', 'inSelection'] });
    const edit = query.replace('A-1, B-22, C-3', 'all', [{ start: 0, end: 9 }]);
    assertSome(
        Option.map(edit, ({ text, count, selection }) => ({ text, count, selection })),
        { text: '1A $ [A-1], 22B $ [B-22], C-3', count: 2, selection: [{ start: 0, end: 24 }] },
    );
});
