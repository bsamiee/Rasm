import { it } from '@effect/vitest';
import { Ladder } from '@rasm/web-media/ladder';
import { Array, ByteSize, Option, Schema } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const formats = [{ mime: 'image/webp', quality: 0.8 }] as const;

const between = (minimum: number, maximum: number) => Schema.Int.check(Schema.isBetween({ minimum, maximum }));
const sizeOf = (width: number, overhead: number) => overhead + width ** 2;
const walk = (ladder: Ladder, original: number, overhead = 0) => Array.unfold<readonly { readonly width: number; readonly size: ByteSize.ByteSize }[], number>([], (rungs) => Option.map(ladder.nextWidth(original, rungs), (width) => [width, [...rungs, { width, size: ByteSize.bytes(sizeOf(width, overhead)) }]]));

// --- [TESTS] ---------------------------------------------------------------------------

it('takes both ends of each slot at every density, once, from the widest down and never above the original', () => {
    const ladder = Ladder.make({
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

    expect(walk(ladder, 1000)).toStrictEqual([1000, 900, 800, 720, 600, 480, 450, 300]);
});

it('spreads a budget of rungs evenly over the bytes between the original and the smallest width', () => {
    const ladder = Ladder.make({ widths: { _tag: 'Bytes', minimumWidth: 500, minimumStep: ByteSize.bytes(1), maximumCount: 4 }, formats });

    expect(walk(ladder, 1000)).toStrictEqual([1000, 866, 707, 500]);
});

it.prop(
    'ends every walk on the smallest width, within its count, each width before the last expected to save a step',
    { original: between(1, 8000), minimumWidth: between(1, 8000), step: between(1, 50_000_000), maximumCount: between(2, 12), overhead: between(0, 50_000_000) },
    ({ original, minimumWidth, step, maximumCount, overhead }) => {
        const widths = walk(Ladder.make({ widths: { _tag: 'Bytes', minimumWidth, minimumStep: ByteSize.bytes(step), maximumCount }, formats }), original, overhead);
        const savings = Array.zipWith(widths, widths.slice(1), (wider, narrower) => sizeOf(wider, overhead) * (1 - (narrower / wider) ** 2));

        expect([widths[0], widths.at(-1), widths.length <= maximumCount]).toStrictEqual([original, Math.min(original, minimumWidth), true]);
        expect(savings.slice(0, -1).filter((saved) => saved * (1 + 2 ** -40) < step)).toStrictEqual([]);
    },
);

it.each([
    { expected: 'byte step above zero', input: { widths: { _tag: 'Bytes', minimumWidth: 100, minimumStep: ByteSize.bytes(0), maximumCount: 3 }, formats } },
    { expected: 'greater than or equal to 2', input: { widths: { _tag: 'Bytes', minimumWidth: 100, minimumStep: ByteSize.bytes(1), maximumCount: 1 }, formats } },
    { expected: 'minimum at most maximum', input: { widths: { _tag: 'Layout', slots: [{ minimum: 500, maximum: 200 }], density: { minimum: 1, maximum: 2 } }, formats } },
    { expected: 'minimum at most maximum', input: { widths: { _tag: 'Layout', slots: [{ minimum: 200, maximum: 500 }], density: { minimum: 2, maximum: 1 } }, formats } },
    { expected: 'one row per format', input: { widths: { _tag: 'Bytes', minimumWidth: 100, minimumStep: ByteSize.bytes(1), maximumCount: 3 }, formats: [...formats, ...formats] } },
])('refuses a ladder without $expected', ({ expected, input }) => {
    expect(() => Schema.decodeUnknownSync(Ladder)(input)).toThrow(expected);
});
