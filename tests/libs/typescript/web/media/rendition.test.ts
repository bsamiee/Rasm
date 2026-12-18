import { it } from '@effect/vitest';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, ByteSize, Option, Schema } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const formats = [{ mime: 'image/webp', quality: 0.8 }] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('rendition planning', () => {
    it('uses slot endpoints and density boundaries in a descending, unique ladder capped at original width', () => {
        const ladder = Rendition.Ladder.make({
            widths: {
                _tag: 'Layout',
                slots: [
                    { minimum: 240, maximum: 360 },
                    { minimum: 640, maximum: 800 },
                ],
                density: { minimum: 1.25, maximum: 2.5 },
            },
            formats,
        });
        const widths = Array.unfold<readonly Pick<Rendition, 'width' | 'size'>[], number>([], (rungs) => Option.map(Rendition.next(ladder, 1000, rungs), (width) => [width, [...rungs, { width, size: ByteSize.bytes(1) }]]));

        expect(widths).toStrictEqual([1000, 900, 800, 720, 600, 480, 450, 300]);
    });

    it('allocates byte steps from measured sizes, ends on the minimum width and respects the rung limit', () => {
        const ladder = Rendition.Ladder.make({ widths: { _tag: 'Bytes', minimum: 500, step: ByteSize.bytes(1), limit: 4 }, formats });
        const rungs = [
            { width: 1000, size: ByteSize.bytes(1_000_000) },
            { width: 866, size: ByteSize.bytes(750_000) },
            { width: 707, size: ByteSize.bytes(500_000) },
            { width: 500, size: ByteSize.bytes(250_000) },
        ];

        expect(Array.makeBy(rungs.length + 1, (index) => Rendition.next(ladder, 1000, rungs.slice(0, index)))).toStrictEqual([Option.some(1000), Option.some(866), Option.some(707), Option.some(500), Option.none()]);
    });

    it('uses the caller byte step to jump directly to the minimum when smaller encodes cannot save more', () => {
        const ladder = Rendition.Ladder.make({ widths: { _tag: 'Bytes', minimum: 320, step: ByteSize.bytes(50_000), limit: 10 }, formats });
        const rungs = [
            { width: 900, size: ByteSize.bytes(30_000) },
            { width: 320, size: ByteSize.bytes(8000) },
        ];

        expect([Rendition.next(ladder, 900, rungs.slice(0, 1)), Rendition.next(ladder, 900, rungs)]).toStrictEqual([Option.some(320), Option.none()]);
    });

    it.each([
        { name: 'zero step', widths: { _tag: 'Bytes', minimum: 100, step: ByteSize.bytes(0), limit: 3 }, formats },
        { name: 'one-rung byte ladder', widths: { _tag: 'Bytes', minimum: 100, step: ByteSize.bytes(1), limit: 1 }, formats },
        { name: 'inverted slot span', widths: { _tag: 'Layout', slots: [{ minimum: 500, maximum: 200 }], density: { minimum: 1, maximum: 2 } }, formats },
        { name: 'inverted density span', widths: { _tag: 'Layout', slots: [{ minimum: 200, maximum: 500 }], density: { minimum: 2, maximum: 1 } }, formats },
        { name: 'duplicate format', widths: { _tag: 'Bytes', minimum: 100, step: ByteSize.bytes(1), limit: 3 }, formats: [...formats, ...formats] },
    ])('rejects $name', (input) => {
        expect(() => Schema.decodeUnknownSync(Rendition.Ladder)(input)).toThrow(Schema.SchemaError);
    });

    it('orders alternative sources by browser preference, preserves each group and builds valid width descriptors', () => {
        const inputs = [
            { mime: 'image/png', width: 400, src: '/small.png' },
            { mime: 'image/webp', width: 400, src: '/small.webp' },
            { mime: 'image/jpeg', width: 800, src: '/large.jpg' },
            { mime: 'image/jxl', width: 800, src: '/large.jxl' },
            { mime: 'image/avif', width: 800, src: '/large.avif' },
            { mime: 'image/webp', width: 800, src: '/large.webp' },
            { mime: 'image/gif', width: 800, src: '/original.gif' },
        ] as const;

        expect(Rendition.sources(inputs).map(({ mime, renditions }) => [mime, Rendition.srcset(renditions, ({ src }) => src)])).toStrictEqual([
            ['image/jxl', '/large.jxl 800w'],
            ['image/avif', '/large.avif 800w'],
            ['image/webp', '/small.webp 400w, /large.webp 800w'],
            ['image/jpeg', '/large.jpg 800w'],
            ['image/png', '/small.png 400w'],
            ['image/gif', '/original.gif 800w'],
        ]);
    });

    it.prop(
        'produces strictly descending widths bounded by original width across arbitrary layout ladders',
        { original: Schema.Int.check(Schema.isBetween({ minimum: 200, maximum: 4000 })), slotMin: Schema.Int.check(Schema.isBetween({ minimum: 100, maximum: 600 })), slotSpan: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 600 })) },
        ({ original, slotMin, slotSpan }) => {
            const ladder = Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: slotMin, maximum: slotMin + slotSpan }], density: { minimum: 1, maximum: 2 } }, formats });
            const widths = Array.unfold<readonly Pick<Rendition, 'width' | 'size'>[], number>([], (rungs) => Option.map(Rendition.next(ladder, original, rungs), (width) => [width, [...rungs, { width, size: ByteSize.bytes(1) }]]));

            expect(widths.every((width) => width <= original)).toBe(true);
            expect(Array.window(widths, 2).every(([prev, next]) => prev > next)).toBe(true);
        },
        { arbitrary: { seed: 2032 } },
    );
});
