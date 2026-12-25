import { assert, layer } from '@effect/vitest';
import { DecodedImage } from '@rasm/web-media/ingest/decoded-image';
import { WasmEncoders } from '@rasm/web-media/ingest/wasm-encoders';
import { Array, Effect } from 'effect';
import { samplePicture } from '#/sample-picture.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const stripes = samplePicture(
    64,
    32,
    Array.makeBy(64, (x) => [`hsl(${(x * 47) % 360} 90% ${20 + ((x * 13) % 60)}%)`, x, 0] as const),
);

// --- [TESTS] ---------------------------------------------------------------------------

layer(WasmEncoders.layer)('encoders beside the canvas', (it) => {
    it.effect.each([
        { mime: 'image/jxl', offset: 0, signature: 'ff0a' },
        { mime: 'image/avif', offset: 4, signature: '6674797061766966' },
        { mime: 'image/webp', offset: 8, signature: '5745425056503820' },
    ] as const)(
        'writes $mime with settings no canvas takes',
        Effect.fnUntraced(function* ({ mime, offset, signature }) {
            const { encode } = yield* DecodedImage.decode((yield* stripes).canvas, 'stripes');
            const { rendition, blob } = yield* encode({ width: 64, mime, quality: 0.6, effort: 0.2 });
            const bytes = yield* Effect.promise(() => blob.slice(offset, offset + signature.length / 2).bytes());

            assert.deepStrictEqual([bytes.toHex(), rendition.width, rendition.height, blob.type], [signature, 64, 32, mime]);
        }),
    );

    it.effect(
        'writes a lossless WebP that decodes to the pixels it was given, where a lossy one does not',
        Effect.fnUntraced(function* () {
            const { encode, sample } = yield* DecodedImage.decode((yield* stripes).canvas, 'stripes');
            const pixels = (blob: Blob) => Effect.flatMap(DecodedImage.decode(blob, 'encoded'), ({ sample: read }) => Effect.map(read({ maxSize: 64, colorSpace: 'srgb' }), ({ data }) => [...data]));
            const [lossless, lossy] = yield* Effect.forEach(['lossless', 0.9] as const, (quality) => encode({ width: 64, mime: 'image/webp', quality, effort: 0 }).pipe(Effect.flatMap(({ blob }) => pixels(blob))));
            const { data } = yield* sample({ maxSize: 64, colorSpace: 'srgb' });

            assert.deepStrictEqual(lossless, [...data]);
            assert.notDeepEqual(lossy, [...data]);
        }),
    );
});
