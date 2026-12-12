import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, ByteSize, DateTime, Duration, Effect, Option, Schema } from 'effect';
import { TestSchema } from 'effect/testing';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const jpeg = { mime: 'image/jpeg', width: 640, height: 360, size: ByteSize.bytes(12_000) } as const;
const base = { width: 1280, height: 720, mime: 'image/jpeg', kind: 'image', renditions: [jpeg] } as const;
const formats = [{ mime: 'image/webp', quality: 0.8 }] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('media assets', () => {
    it('decodes each media kind with its native timed, framed and rendition payload', () => {
        const captured = '2024-04-13T15:42:07.000+03:30';
        const metadata = { captured, creator: 'Architect' };
        const assets = [
            { ...base, metadata },
            { kind: 'video', mime: 'video/mp4', width: 1920, height: 1080, duration: 2500, codecs: ['avc1.640028'], dynamicRange: { _tag: 'High', transfer: 'pq' }, poster: [jpeg] },
            { kind: 'audio', mime: 'audio/wav', duration: 750, codecs: ['pcm-s16'], peaks: 'AH+A/w==' },
            { kind: 'model', mime: 'model/gltf-binary', poster: [jpeg], color: '#aabbcc' },
        ] as const satisfies readonly (typeof MediaAsset.Encoded)[];
        const decoded = assets.map((asset) => Schema.decodeSync(MediaAsset)(asset));

        expect(
            decoded.map(
                MediaAsset.match({
                    image: (asset) => Option.fromUndefinedOr(asset.metadata?.captured).pipe(Option.getOrThrow, DateTime.formatIsoZoned),
                    video: (asset) => [Duration.toMillis(asset.duration), asset.dynamicRange, asset.poster[0]?.width],
                    audio: (asset) => [Duration.toMillis(asset.duration), Array.fromIterable(asset.peaks)],
                    model: (asset) => [asset.color, asset.poster[0]?.mime],
                }),
            ),
        ).toStrictEqual([captured, [2500, { _tag: 'High', transfer: 'pq' }, 640], [750, [0, 127, 128, 255]], ['#aabbcc', 'image/jpeg']]);
        expect(decoded.map((asset) => Schema.encodeSync(MediaAsset)(asset))).toStrictEqual(assets);
    });

    it.each([
        { name: 'wrong MIME family', input: { ...base, mime: 'video/mp4' } },
        { name: 'duplicate format and width despite different byte size', input: { ...base, renditions: [jpeg, { ...jpeg, size: ByteSize.bytes(9000) }] } },
    ])('rejects $name', ({ input }) => {
        expect(() => Schema.decodeUnknownSync(MediaAsset)(input)).toThrow(Schema.SchemaError);
    });

    it('accepts equal rendition widths across distinct codecs and equal codecs across widths', () => {
        const renditions = [jpeg, { ...jpeg, mime: 'image/avif' }, { ...jpeg, width: 320, height: 180 }] as const;
        const asset = Schema.decodeSync(MediaAsset.cases.image)({ ...base, renditions });

        expect(Schema.encodeSync(MediaAsset.cases.image)(asset).renditions).toStrictEqual(renditions);
    });
});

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

    it.effect(
        'verifies Rendition.Focus and Rendition schema round-trips with TestSchema.Asserts',
        Effect.fnUntraced(function* () {
            yield* new TestSchema.Asserts(Rendition.Focus).verifyRoundTripEffect({ seed: 501, runs: 20 });
            yield* new TestSchema.Asserts(Rendition.Format).verifyRoundTripEffect({ seed: 502, runs: 20 });
        }),
    );

    it.prop(
        'produces strictly descending widths bounded by original width across arbitrary layout ladders',
        {
            original: Schema.Int.check(Schema.isBetween({ minimum: 200, maximum: 4000 })),
            slotMin: Schema.Int.check(Schema.isBetween({ minimum: 100, maximum: 600 })),
            slotSpan: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 600 })),
        },
        ({ original, slotMin, slotSpan }) => {
            const ladder = Rendition.Ladder.make({
                widths: { _tag: 'Layout', slots: [{ minimum: slotMin, maximum: slotMin + slotSpan }], density: { minimum: 1, maximum: 2 } },
                formats,
            });
            const widths = Array.unfold<readonly Pick<Rendition, 'width' | 'size'>[], number>([], (rungs) => Option.map(Rendition.next(ladder, original, rungs), (width) => [width, [...rungs, { width, size: ByteSize.bytes(1) }]]));

            expect(widths.every((width) => width <= original)).toBe(true);
            expect(Array.window(widths, 2).every(([prev, next]) => prev > next)).toBe(true);
        },
        { arbitrary: { seed: 2032 } },
    );
});
