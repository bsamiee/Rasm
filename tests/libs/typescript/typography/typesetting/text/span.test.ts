import { assert, it } from '@effect/vitest';
import { Span } from '@rasm/typography/text/span';
import { Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('merges adjacent identical runs in Span.sliceRuns and computes Span.hull and intersection', () => {
    const sliced = Span.make({ start: 2, end: 8 }).sliceRuns([
        { text: 'abc', tag: 1 },
        { text: 'def', tag: 1 },
        { text: 'ghi', tag: 2 },
    ]);
    assert.deepStrictEqual(
        sliced.map(({ text, tag, span }) => ({ text, tag, start: span.start, end: span.end })),
        [
            { text: 'cdef', tag: 1, start: 2, end: 6 },
            { text: 'gh', tag: 2, start: 6, end: 8 },
        ],
    );
    const first = Span.make({ start: 1, end: 5 });
    const second = Span.make({ start: 3, end: 9 });
    assert.deepStrictEqual(Span.hull([first, second]), Span.make({ start: 1, end: 9 }));
    assert.deepStrictEqual(Option.getOrUndefined(first.intersection(second)), Span.make({ start: 3, end: 5 }));
    assert.isTrue(Option.isNone(Span.make({ start: 0, end: 2 }).intersection(Span.make({ start: 2, end: 4 }))));
});
