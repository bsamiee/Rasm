import { assert, it } from '@effect/vitest';
import { Encoder, EncoderSurface } from '@rasm/web-media/ingest/encoder';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, ByteSize, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixelAt = Effect.fnUntraced(function* (blob: Blob, x: number, y: number, colorSpace: PredefinedColorSpace = 'srgb') {
    const bitmap = yield* Effect.acquireRelease(
        Effect.promise(() => createImageBitmap(blob)),
        (image) => Effect.sync(() => image.close()),
    );
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(bitmap.width, bitmap.height).getContext('2d', { colorSpace }));
    context.drawImage(bitmap, 0, 0);
    return { width: bitmap.width, height: bitmap.height, rgba: [...context.getImageData(x, y, 1, 1).data] };
}, Effect.scoped);

// --- [FIXTURES] ------------------------------------------------------------------------

const redThenBlue = Effect.fnUntraced(function* (width: number, height: number) {
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(width, height).getContext('2d'));
    const landscape = width > height;
    context.fillStyle = 'red';
    context.fillRect(0, 0, width, height);
    context.fillStyle = 'blue';
    context.fillRect(landscape ? width / 2 : 0, landscape ? 0 : height / 2, width, height);
    return context.canvas;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { width: 80, height: 40, focus: { x: 0, y: 0.5 }, rgba: [255, 0, 0, 255] },
    { width: 80, height: 40, focus: { x: 1, y: 0.5 }, rgba: [0, 0, 255, 255] },
    { width: 40, height: 80, focus: { x: 0.5, y: 0 }, rgba: [255, 0, 0, 255] },
    { width: 40, height: 80, focus: { x: 0.5, y: 1 }, rgba: [0, 0, 255, 255] },
])(
    'crops a $width by $height source to a square around $focus from a bitmap, a file and a canvas alike',
    Effect.fnUntraced(function* ({ width, height, focus, rgba }) {
        const canvas = yield* redThenBlue(width, height);
        const file = yield* Effect.promise(() => canvas.convertToBlob());
        const target = { subject: 'halves.png', width: 20, mime: 'image/png', colorSpace: 'srgb', crop: { aspect: 1, focus: Rendition.Focus.make(focus) } } as const;
        const encoded = yield* Effect.all([Effect.flatMap(Encoder.decode(file, target.subject), (bitmap) => Encoder.encode(bitmap, target)), Encoder.transcode(file, target), Encoder.transcode(canvas, target)]);

        assert.deepStrictEqual(
            yield* Effect.forEach(encoded, ({ blob }) => pixelAt(blob, 10, 10)),
            Array.makeBy(encoded.length, () => ({ width: 20, height: 20, rgba })),
        );
    }),
);

it.effect.each([
    { mime: 'image/webp', offset: 8, signature: '57454250' },
    { mime: 'image/jpeg', offset: 0, signature: 'ffd8ff' },
    { mime: 'image/png', offset: 0, signature: '89504e470d0a1a0a' },
] as const)(
    'writes $mime bytes at the requested width and reports their measured size',
    Effect.fnUntraced(function* ({ mime, offset, signature }) {
        const { rendition, blob } = yield* Encoder.transcode(yield* redThenBlue(160, 80), { width: 40, mime, quality: 0.9, subject: 'halves' });
        const { width, height } = yield* pixelAt(blob, 10, 10);
        const bytes = yield* Effect.promise(() => blob.slice(offset, offset + signature.length / 2).bytes());
        assert.deepStrictEqual([bytes.toHex(), blob.type, rendition.mime, ByteSize.toUnit(rendition.size, 'B'), rendition.width, rendition.height, width, height], [signature, mime, mime, blob.size, 40, 20, 40, 20]);
    }),
);

it.effect(
    'keeps a display-p3 primary that sRGB would desaturate',
    Effect.fnUntraced(function* () {
        const context = yield* Effect.fromNullishOr(new OffscreenCanvas(8, 8).getContext('2d', { colorSpace: 'display-p3' }));
        context.fillStyle = 'color(display-p3 1 0 0)';
        context.fillRect(0, 0, 8, 8);
        const { blob } = yield* Encoder.transcode(context.canvas, { width: 8, mime: 'image/png', subject: 'primary' });
        const {
            rgba: [red = 0, green = 255],
        } = yield* pixelAt(blob, 4, 4, 'display-p3');

        assert.isAbove(red, 250);
        assert.isBelow(green, 5);
    }),
);

it.effect(
    'leaves nothing of an opaque render under a transparent one on the same surface',
    Effect.fnUntraced(function* () {
        const surface = yield* EncoderSurface.make({ colorSpace: 'srgb' });
        const empty = yield* Effect.fromNullishOr(new OffscreenCanvas(40, 20).getContext('2d'));
        const target = { width: 40, mime: 'image/png', colorSpace: 'srgb', surface, subject: 'reused' } as const;
        yield* Encoder.transcode(yield* redThenBlue(40, 20), target);
        const { blob } = yield* Encoder.transcode(empty.canvas, target);

        assert.deepStrictEqual((yield* pixelAt(blob, 10, 10)).rgba, [0, 0, 0, 0]);
    }),
);

it.effect(
    'gives each of two concurrent renders the dimensions it asked for until it ends',
    Effect.fnUntraced(function* () {
        const surface = yield* EncoderSurface.make();
        const extents = [
            [8, 4],
            [4, 8],
        ] as const;

        assert.deepStrictEqual(yield* Effect.forEach(extents, ([width, height]) => surface.render(width, height, (canvas) => Effect.yieldNow.pipe(Effect.andThen(Effect.sync(() => [canvas.width, canvas.height] as const)))), { concurrency: 'unbounded' }), [...extents]);
    }),
);

it.effect.each([
    { max: 40, extent: [40, 20] },
    { max: 80, extent: [80, 40] },
    { max: 81, extent: [80, 40] },
])(
    'samples an 80 by 40 image within $max pixels without enlarging it',
    Effect.fnUntraced(function* ({ max, extent }) {
        const bitmap = yield* Encoder.decode(yield* redThenBlue(80, 40), 'halves');
        const { width, height } = yield* Encoder.sample(bitmap, { max, subject: 'halves' });

        assert.deepStrictEqual([width, height], extent);
    }),
);

it.effect(
    'closes a decoded bitmap when its scope ends',
    Effect.fnUntraced(function* () {
        const bitmap = yield* Effect.scoped(Encoder.decode(yield* redThenBlue(8, 4), 'halves'));

        assert.strictEqual(bitmap.width, 0);
    }),
);

it.effect(
    'refuses bytes that hold no image, a surface of another color space and a format no encoder writes',
    Effect.fnUntraced(function* () {
        const canvas = yield* redThenBlue(8, 4);
        const surface = yield* EncoderSurface.make({ colorSpace: 'display-p3' });
        const refused = yield* Effect.all([
            Effect.flip(Encoder.decode(new Blob(['no image']), 'broken.png')),
            Effect.flip(Encoder.transcode(canvas, { width: 8, mime: 'image/png', colorSpace: 'srgb', surface, subject: 'mismatch.png' })),
            Effect.flip(Encoder.transcode(canvas, { width: 8, mime: 'image/jxl', subject: 'halves.jxl' })),
        ]);

        assert.deepStrictEqual(
            refused.map(({ subject, reason }) => [subject, reason._tag]),
            [
                ['broken.png', 'Unreadable'],
                ['mismatch.png', 'Unsupported'],
                ['halves.jxl', 'Unsupported'],
            ],
        );
    }),
);
