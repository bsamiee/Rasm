import { assert, describe, it } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { Option, Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Box, () => {
    const box = Box.make({ x: 2, y: 5, width: 8, height: 15 });

    it('orders bounds given the wrong way round', () => {
        assert.deepStrictEqual(Box.fromBounds({ minX: 10, minY: 20, maxX: 2, maxY: 5 }), box);
    });

    it.each([
        { boxes: [], union: Option.none() },
        { boxes: [box, Box.make({ x: -3, y: 8, width: 14, height: 0 }), Box.make({ x: 7, y: -4, width: 1, height: 12 })], union: Option.some(Box.make({ x: -3, y: -4, width: 14, height: 24 })) },
    ])('encloses every box in $boxes', ({ boxes, union }) => {
        assert.deepStrictEqual(Box.unionAll(boxes), union);
    });

    it.each([
        { horizontal: 2, inset: Option.some(Box.make({ x: 4, y: 8, width: 4, height: 9 })), empty: Option.some(false) },
        { horizontal: 4, inset: Option.some(Box.make({ x: 6, y: 8, width: 0, height: 9 })), empty: Option.some(true) },
        { horizontal: 4.01, inset: Option.none(), empty: Option.none() },
    ])('insets a width of 8 by $horizontal on each side until nothing is left', ({ horizontal, inset, empty }) => {
        const result = box.inset(horizontal, 3);
        assert.deepStrictEqual([result, Option.map(result, ({ isEmpty }) => isEmpty)], [inset, empty]);
    });

    it.each([
        { horizontal: 1, vertical: 2, expected: Box.make({ x: 1, y: 3, width: 10, height: 19 }) },
        { horizontal: -10, vertical: -2, expected: Box.make({ x: 6, y: 7, width: 0, height: 11 }) },
    ])('pads by $horizontal and $vertical about its center, down to zero', ({ horizontal, vertical, expected }) => {
        assert.deepStrictEqual(box.pad(horizontal, vertical), expected);
    });

    it.each([
        { place: 'over a corner', other: Box.make({ x: 5, y: 10, width: 10, height: 20 }), overlap: Option.some(Box.make({ x: 5, y: 10, width: 5, height: 10 })) },
        { place: 'against an edge', other: Box.make({ x: 10, y: 6, width: 5, height: 4 }), overlap: Option.some(Box.make({ x: 10, y: 6, width: 0, height: 4 })) },
        { place: 'apart', other: Box.make({ x: 11, y: 5, width: 5, height: 5 }), overlap: Option.none() },
    ])('shares with a box $place what both hold', ({ other, overlap }) => {
        assert.deepStrictEqual(box.intersect(other), overlap);
    });

    it('reads a viewBox of signs, exponents, and commas, and writes it with spaces', () => {
        const viewBox = Box.make({ x: -1.5, y: 2.5, width: 100, height: 50 });
        assert.deepStrictEqual(Schema.decodeSync(Box.ViewBox)('  -1.5, +2.5 1.E2, 50 '), viewBox);
        assert.strictEqual(Schema.encodeSync(Box.ViewBox)(viewBox), '-1.5 2.5 100 50');
    });

    it.each([
        { fault: 'three numbers', text: '1 2 3', reason: 'four SVG viewBox numbers' },
        { fault: 'two commas in a row', text: '1,,2 3 4', reason: 'four SVG viewBox numbers' },
        { fault: 'a negative width', text: '0 0 -1 5', reason: '["width"]' },
    ])('says that a viewBox has $fault', ({ text, reason }) => {
        assert.include(Result.getOrThrow(Result.flip(Schema.decodeResult(Box.ViewBox)(text))).message, reason);
    });
});
