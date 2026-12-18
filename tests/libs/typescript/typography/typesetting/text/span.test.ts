import { assert, it } from '@effect/vitest';
import { Span } from '@rasm/typography/text/span';
import { Array, Option, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { start: 3, end: 3, decoded: Option.some(Span.make({ start: 3, end: 3 })) },
    { start: 3, end: 2, decoded: Option.none() },
])('decodes a span from $start to $end only when its start does not pass its end', ({ start, end, decoded }) => {
    assert.deepStrictEqual(Schema.decodeUnknownOption(Span)({ start, end }), decoded);
});

it.each([
    { span: Span.make({ start: 2, end: 5 }), held: [false, false, true, true, true, false, false] },
    { span: Span.make({ start: 3, end: 3 }), held: [false, false, false, false, false, false, false] },
])('holds the offsets of [$span.start, $span.end) from its start up to but not including its end', ({ span, held }) => {
    assert.deepStrictEqual(
        Array.makeBy(held.length, (offset) => span.contains(offset)),
        held,
    );
});

it.each([
    { first: Span.make({ start: 1, end: 5 }), second: Span.make({ start: 3, end: 9 }), shared: Option.some(Span.make({ start: 3, end: 5 })) },
    { first: Span.make({ start: 2, end: 8 }), second: Span.make({ start: 3, end: 4 }), shared: Option.some(Span.make({ start: 3, end: 4 })) },
    { first: Span.make({ start: 0, end: 2 }), second: Span.make({ start: 2, end: 4 }), shared: Option.none() },
    { first: Span.make({ start: 0, end: 1 }), second: Span.make({ start: 5, end: 6 }), shared: Option.none() },
    { first: Span.make({ start: 3, end: 3 }), second: Span.make({ start: 1, end: 6 }), shared: Option.none() },
])('intersects [$first.start, $first.end) with [$second.start, $second.end) in the offsets both hold', ({ first, second, shared }) => {
    assert.deepStrictEqual(first.intersection(second), shared);
});

it.prop('holds an offset in the intersection of two spans exactly when both spans hold it', { first: Span, second: Span }, ({ first, second }) => {
    const bounds = [first.start, first.end, second.start, second.end].flatMap((bound) => [bound - 1, bound]);
    assert.deepStrictEqual(
        bounds.map((offset) => Option.exists(first.intersection(second), (shared) => shared.contains(offset))),
        bounds.map((offset) => first.contains(offset) && second.contains(offset)),
    );
});

it.each([
    { spans: [Span.make({ start: 1, end: 5 }), Span.make({ start: 3, end: 9 })], hull: Span.make({ start: 1, end: 9 }) },
    { spans: [Span.make({ start: 6, end: 9 }), Span.make({ start: 1, end: 3 })], hull: Span.make({ start: 1, end: 9 }) },
    { spans: [Span.make({ start: 4, end: 4 })], hull: Span.make({ start: 4, end: 4 }) },
] as const)('spans from the least start to the greatest end of its spans in the hull [$hull.start, $hull.end)', ({ spans, hull }) => {
    assert.deepStrictEqual(Span.hull(spans), hull);
});

it('bounds the grapheme clusters of a span as offsets into the whole text (UAX #29 GB9, GB12)', () => {
    assert.deepStrictEqual(Span.graphemes('xe\u{301}\u{1F1EB}\u{1F1F7}y', Span.make({ start: 1, end: 7 })), [Span.make({ start: 1, end: 3 }), Span.make({ start: 3, end: 7 })]);
});

it.each([
    {
        span: Span.make({ start: 2, end: 8 }),
        runs: [
            { text: 'abc', tag: 1 },
            { text: 'def', tag: 1 },
            { text: 'ghi', tag: 2 },
        ],
        sliced: [
            { text: 'cdef', tag: 1, span: Span.make({ start: 2, end: 6 }) },
            { text: 'gh', tag: 2, span: Span.make({ start: 6, end: 8 }) },
        ],
    },
    {
        span: Span.make({ start: 0, end: 3 }),
        runs: [
            { text: 'a', tag: 1 },
            { text: 'b', tag: 2 },
            { text: 'c', tag: 1 },
        ],
        sliced: [
            { text: 'a', tag: 1, span: Span.make({ start: 0, end: 1 }) },
            { text: 'b', tag: 2, span: Span.make({ start: 1, end: 2 }) },
            { text: 'c', tag: 1, span: Span.make({ start: 2, end: 3 }) },
        ],
    },
    {
        span: Span.make({ start: 4, end: 6 }),
        runs: [
            { text: 'ab', tag: 1 },
            { text: 'cd', tag: 1 },
        ],
        sliced: [],
    },
    { span: Span.make({ start: 0, end: 2 }), runs: [], sliced: [] },
])('merges adjacent runs of equal fields and clips them to [$span.start, $span.end)', ({ span, runs, sliced }) => {
    assert.deepStrictEqual(span.sliceRuns(runs), sliced);
});
