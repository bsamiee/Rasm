import { assert, it, vi } from '@effect/vitest';
import { DecodedImage } from '@rasm/web-media/ingest/decoded-image';
import { Ladder } from '@rasm/web-media/ladder';
import { Rendition } from '@rasm/web-media/rendition';
import { ByteSize, Effect, Result, Struct } from 'effect';
import { samplePicture } from '#/sample-picture.browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixelAt = Effect.fnUntraced(function* (blob: Blob, x: number, y: number) {
    const { bitmap, sample } = yield* DecodedImage.decode(blob, 'encoded');
    const { data } = yield* sample({ maxSize: Math.max(bitmap.width, bitmap.height), colorSpace: 'srgb' });
    const start = 4 * (y * bitmap.width + x);
    return { width: bitmap.width, height: bitmap.height, rgba: [...data.subarray(start, start + 4)] };
}, Effect.scoped);

// --- [FIXTURES] ------------------------------------------------------------------------

const redThenBlue = (width: number, height: number) =>
    samplePicture(width, height, [
        ['red', 0, 0],
        ['blue', width > height ? width / 2 : 0, width > height ? 0 : height / 2],
    ]);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { width: 80, height: 40, focalPoint: { x: 0, y: 0.5 }, rgba: [255, 0, 0, 255] },
    { width: 80, height: 40, focalPoint: { x: 1, y: 0.5 }, rgba: [0, 0, 255, 255] },
    { width: 40, height: 80, focalPoint: { x: 0.5, y: 0 }, rgba: [255, 0, 0, 255] },
    { width: 40, height: 80, focalPoint: { x: 0.5, y: 1 }, rgba: [0, 0, 255, 255] },
])(
    'crops a $width by $height file and canvas to a square around $focalPoint',
    Effect.fnUntraced(function* ({ width, height, focalPoint, rgba }) {
        const { canvas, file } = yield* redThenBlue(width, height);
        const crop = { aspect: 1, focalPoint: Rendition.FocalPoint.make(focalPoint) };
        const cropped = yield* Effect.forEach([file, canvas], (source) => Effect.flatMap(DecodedImage.decode(source, 'halves.png'), ({ encode }) => encode({ width: 20, mime: 'image/png', colorSpace: 'srgb', crop })));

        assert.deepStrictEqual(yield* Effect.forEach(cropped, ({ blob }) => pixelAt(blob, 10, 10)), [
            { width: 20, height: 20, rgba },
            { width: 20, height: 20, rgba },
        ]);
    }),
);

it.effect.each([
    { mime: 'image/jpeg', offset: 0, signature: 'ffd8ff' },
    { mime: 'image/png', offset: 0, signature: '89504e470d0a1a0a' },
] as const)(
    'writes $mime bytes at the requested width and the nearest whole height, and reports their measured size',
    Effect.fnUntraced(function* ({ mime, offset, signature }) {
        const { encode } = yield* DecodedImage.decode((yield* redThenBlue(96, 54)).canvas, 'halves');
        const { rendition, blob } = yield* encode({ width: 25, mime });
        const { width, height } = yield* pixelAt(blob, 10, 10);
        const bytes = yield* Effect.promise(() => blob.slice(offset, offset + signature.length / 2).bytes());

        assert.deepStrictEqual([bytes.toHex(), rendition.mime, ByteSize.toUnit(rendition.size, 'B'), rendition.width, rendition.height, width, height], [signature, blob.type, blob.size, 25, 14, 25, 14]);
    }),
);

it.effect.each([
    { maxSize: 40, extent: [40, 20] },
    { maxSize: 80, extent: [80, 40] },
    { maxSize: 81, extent: [80, 40] },
])(
    'samples an 80 by 40 image within $maxSize pixels without enlarging it',
    Effect.fnUntraced(function* ({ maxSize, extent }) {
        const { sample } = yield* DecodedImage.decode((yield* redThenBlue(80, 40)).canvas, 'halves');
        const { width, height } = yield* sample({ maxSize });

        assert.deepStrictEqual([width, height], extent);
    }),
);

it.effect(
    'keeps no rendition larger than the file it replaces',
    Effect.fnUntraced(function* () {
        const { file } = yield* redThenBlue(8, 4);
        const { renditions } = yield* DecodedImage.decode(file, 'halves.png');
        const ladder = Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 4, maximum: 8 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jpeg' }] });
        const written = yield* renditions(ladder);

        assert.deepStrictEqual([written.map(({ rendition }) => rendition.width), yield* renditions(ladder, { original: file })], [[8, 4], []]);
    }),
);

it.effect(
    'closes a decoded bitmap when its scope ends',
    Effect.fnUntraced(function* () {
        const { canvas } = yield* redThenBlue(8, 4);
        const { bitmap } = yield* Effect.scoped(DecodedImage.decode(canvas, 'halves'));

        assert.strictEqual(bitmap.width, 0);
    }),
);

it.effect(
    'refuses bytes that hold no image, a format no encoder writes, and options a canvas cannot follow',
    Effect.fnUntraced(function* () {
        const { encode } = yield* DecodedImage.decode((yield* redThenBlue(8, 4)).canvas, 'halves');
        const refused = yield* Effect.all([Effect.flip(DecodedImage.decode(new Blob(['no image']), 'broken.png')), Effect.flip(encode({ width: 8, mime: 'image/jxl' })), Effect.flip(encode({ width: 8, mime: 'image/webp', quality: 'lossless' }))]);

        assert.deepStrictEqual(
            refused.map(({ subject, reason }) => [subject, reason._tag]),
            [
                ['broken.png', 'Unreadable'],
                ['halves', 'Unsupported'],
                ['halves', 'Unsupported'],
            ],
        );
    }),
);

it.effect(
    'asks a canvas again about a format it could not try for want of memory',
    Effect.fnUntraced(function* () {
        const { canvas } = yield* redThenBlue(8, 4);
        const { encode } = yield* DecodedImage.decode(canvas, 'halves');
        const copy = Effect.result(encode({ width: 8, mime: 'image/webp' }));
        using tried = vi.spyOn(OffscreenCanvas.prototype, 'convertToBlob').mockRejectedValueOnce(new DOMException('Out of memory', 'EncodingError'));
        const refused = yield* Effect.flip(Effect.fromResult(yield* copy));
        const written = yield* Effect.filter(Struct.keys(Rendition.Format.cases), (type) =>
            Effect.map(
                Effect.promise(() => canvas.convertToBlob({ type })),
                (blob) => blob.type === type,
            ),
        );

        assert.deepStrictEqual([refused.reason._tag, tried.mock.settledResults[0]?.type], ['Unsupported', 'rejected']);
        assert.strictEqual(Result.isSuccess(yield* copy), written.includes('image/webp'));
        assert.sameMembers([...(yield* DecodedImage.formats)], written);
    }),
);
