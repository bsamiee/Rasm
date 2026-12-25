import { assert, it } from '@effect/vitest';
import { Span } from '@rasm/typesetting/text/span';
import { Array, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const POSITIONS = '0123456789';
const Offset = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: POSITIONS.length }));
const Bounds = Schema.Tuple([Offset, Offset]);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { span: Span.between(2, 5), held: [false, false, true, true, true, false, false] },
    { span: Span.between(3, 3), held: [false, false, false, false, false, false, false] },
])('holds the offsets of [$span.start, $span.end) from its start up to but not including its end', ({ span, held }) => {
    assert.deepStrictEqual(
        Array.makeBy(held.length, (offset) => span.contains(offset)),
        held,
    );
});

it.prop('intersects the text positions shared by two spans', { first: Bounds, second: Bounds }, ({ first, second }) => {
    const range = ([left, right]: readonly [number, number]) => Span.between(Math.min(left, right), Math.max(left, right));
    const left = range(first);
    const right = range(second);
    const positions = ({ start, end }: Span) => new Set(POSITIONS.slice(start, end));
    const shared = positions(left).intersection(positions(right));
    assert.deepStrictEqual(
        Option.map(left.intersection(right), (span) => span.slice(POSITIONS)),
        shared.size === 0 ? Option.none() : Option.some([...shared].join('')),
    );
});

it.each([
    { spans: [Span.between(1, 5), Span.between(3, 9)], hull: Span.between(1, 9) },
    { spans: [Span.between(6, 9), Span.between(1, 3)], hull: Span.between(1, 9) },
    { spans: [Span.between(4, 4)], hull: Span.between(4, 4) },
] as const)('spans from the least start to the greatest end of its spans in the hull [$hull.start, $hull.end)', ({ spans, hull }) => {
    assert.deepStrictEqual(Span.hull(spans), hull);
});

it('bounds the grapheme clusters of a span as offsets into the whole text (UAX #29 GB9, GB12)', () => {
    assert.deepStrictEqual(Span.graphemes('xe\u{301}\u{1F1EB}\u{1F1F7}y', Span.between(1, 7)), [Span.between(1, 3), Span.between(3, 7)]);
});

it.each([
    {
        span: Span.between(2, 8),
        runs: [
            { text: 'abc', tag: 1 },
            { text: 'def', tag: 1 },
            { text: 'ghi', tag: 2 },
        ],
        sliced: [
            { text: 'cdef', tag: 1, span: Span.between(2, 6) },
            { text: 'gh', tag: 2, span: Span.between(6, 8) },
        ],
    },
    {
        span: Span.between(0, 3),
        runs: [
            { text: 'a', tag: 1 },
            { text: 'b', tag: 2 },
            { text: 'c', tag: 1 },
        ],
        sliced: [
            { text: 'a', tag: 1, span: Span.between(0, 1) },
            { text: 'b', tag: 2, span: Span.between(1, 2) },
            { text: 'c', tag: 1, span: Span.between(2, 3) },
        ],
    },
    {
        span: Span.between(4, 6),
        runs: [
            { text: 'ab', tag: 1 },
            { text: 'cd', tag: 1 },
        ],
        sliced: [],
    },
    { span: Span.between(0, 2), runs: [], sliced: [] },
])('merges adjacent runs of equal fields and clips them to [$span.start, $span.end)', ({ span, runs, sliced }) => {
    assert.deepStrictEqual(span.sliceRuns(runs), sliced);
});

it('decodes a stored span and refuses one that ends before it starts', () => {
    const decode = Schema.decodeUnknownOption(Span.Json);
    assert.deepStrictEqual([decode({ start: 2, end: 5 }), decode({ start: 2, end: 2 }), decode({ start: 5, end: 2 })], [Option.some(Span.between(2, 5)), Option.some(Span.between(2, 2)), Option.none()]);
});

it('keeps the style of the run an empty text holds', () => {
    assert.deepStrictEqual(Span.of('').sliceRuns([{ text: '', style: 'bold' }]), [{ text: '', style: 'bold', span: Span.of('') }]);
});

it.prop('finds the first span holding an offset in entries of any order, as a search from their start does', { bounds: Schema.Array(Bounds).check(Schema.isMaxLength(6)), offset: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 12 })) }, ({ bounds, offset }) => {
    const entries = bounds.map(([left, right], index) => ({ index, span: Span.between(Math.min(left, right), Math.max(left, right)) }));
    const located = Span.locate(entries);
    assert.deepStrictEqual(
        Option.getOrUndefined(located.at(offset)),
        entries.find(({ span }) => span.contains(offset)),
    );
    assert.deepStrictEqual(
        located.within(Span.between(offset, offset + 3)),
        entries.filter(({ span }) => span.overlaps(Span.between(offset, offset + 3))),
    );
});
