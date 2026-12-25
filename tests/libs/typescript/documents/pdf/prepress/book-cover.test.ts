import { assert, describe, it } from '@effect/vitest';
import { BookCover } from '@rasm/pdf/prepress/book-cover';
import { Option, Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const kdp = { _tag: 'Service', service: 'kdp', size: 'us_trade', paper_type: 'white', ink_type: 'bw' } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe('book covers', () => {
    it.for([
        { unit: 'inch', book: { ...kdp, pages: 200, binding_type: 'paperback' }, face: { width: 432, height: 648 }, spine: 200 * 0.002252 * 72, bleed: 9 },
        { unit: 'mm', book: { _tag: 'Custom', unit: 'mm', size: { width: 148, height: 210 }, spine: 12.7, bleed: 3 }, face: { width: (148 / 25.4) * 72, height: (210 / 25.4) * 72 }, spine: 36, bleed: (3 / 25.4) * 72 },
    ] as const)('lays a cover given in $unit out in points, its spine between back and front', ({ book, face, spine, bleed }) => {
        const cover = Result.getOrThrow(BookCover.of(book));
        const faces = [cover.back, Option.getOrThrow(cover.spine), cover.front];
        const edges = [bleed, bleed + face.width, bleed + face.width + spine, bleed + 2 * face.width + spine];
        [
            [cover.media.width, 2 * (face.width + bleed) + spine],
            [cover.media.height, face.height + 2 * bleed],
            [cover.trim.width, 2 * face.width + spine],
            [cover.trim.minX, bleed],
            ...faces.flatMap(({ minX, maxX }, index) => [
                [minX, edges[index]],
                [maxX, edges[index + 1]],
            ]),
        ].forEach(([measured = 0, expected = 0]) => assert.closeTo(measured, expected, 0.1));
    });

    it('binds a hardcover of 75 to 550 pages alone, though a paperback holds fewer and more', () => {
        const bound = [74, 75, 550, 551].map((pages) => Result.match(BookCover.of({ ...kdp, pages, binding_type: 'hardcover' }), { onFailure: ({ reason }) => reason._tag, onSuccess: () => 'bound' }));
        assert.deepStrictEqual(bound, ['Invalid', 'bound', 'bound', 'Invalid']);
    });
});
