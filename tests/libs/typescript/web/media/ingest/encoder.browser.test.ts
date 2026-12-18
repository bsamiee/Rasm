import { assert, describe, it } from '@effect/vitest';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Rendition } from '@rasm/web-media/rendition';
import { ByteSize, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const paintSplitCanvas = Effect.fnUntraced(function* ({ width, height, topColor, bottomColor }: { readonly width: number; readonly height: number; readonly topColor: string; readonly bottomColor: string }) {
    const canvas = new OffscreenCanvas(width, height);
    const context = yield* Effect.fromNullishOr(canvas.getContext('2d', { colorSpace: 'srgb' }));
    context.fillStyle = topColor;
    context.fillRect(0, 0, width, Math.floor(height / 2));
    context.fillStyle = bottomColor;
    context.fillRect(0, Math.floor(height / 2), width, height - Math.floor(height / 2));
    return canvas;
});

const decodePixel = (blob: Blob, { x, y }: { readonly x: number; readonly y: number }) =>
    Effect.scoped(
        Effect.gen(function* () {
            const bitmap = yield* Encoder.decode(blob, 'sample');
            const surface = yield* Encoder.Surface.make({ colorSpace: 'srgb', subject: 'sample' });
            const rgba = yield* surface.render(bitmap.width, bitmap.height, (_canvas, context) =>
                Effect.sync(() => {
                    context.drawImage(bitmap, 0, 0);
                    const [r = 0, g = 0, b = 0, a = 0] = context.getImageData(x, y, 1, 1).data;
                    return [r, g, b, a] as const;
                }),
            );
            return { width: bitmap.width, height: bitmap.height, rgba };
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('encoder', () => {
    it.live(
        'encodes cropped WebP and display-p3 PNG',
        Effect.fnUntraced(function* () {
            const formats = yield* Encoder.formats;
            assert.isTrue(formats.has('image/webp'));
            assert.isTrue(formats.has('image/png'));

            const sourceCanvas = yield* paintSplitCanvas({ width: 1600, height: 1200, topColor: 'rgb(220, 20, 40)', bottomColor: 'rgb(20, 80, 220)' });
            const srgbSurface = yield* Encoder.Surface.make({ colorSpace: 'srgb', subject: 'srgb-surface' });
            const p3Surface = yield* Encoder.Surface.make({ colorSpace: 'display-p3', subject: 'p3-surface' });
            assert.strictEqual(srgbSurface.colorSpace, 'srgb');
            assert.strictEqual(p3Surface.colorSpace, 'display-p3');

            const croppedWebp = yield* Encoder.transcode(sourceCanvas, { width: 320, mime: 'image/webp', quality: 0.9, colorSpace: 'srgb', surface: srgbSurface, crop: { aspect: 1.6, focus: Rendition.Focus.make({ x: 0.5, y: 0 }) }, subject: 'cropped.webp' });
            const webpBytes = new Uint8Array(yield* Effect.promise(() => croppedWebp.blob.arrayBuffer()));
            const webpHeader = new TextDecoder().decode(webpBytes.subarray(0, 12));
            assert.strictEqual(croppedWebp.rendition.width, 320);
            assert.strictEqual(croppedWebp.rendition.height, 200);
            assert.strictEqual(croppedWebp.rendition.mime, 'image/webp');
            assert.strictEqual(ByteSize.toUnit(croppedWebp.rendition.size, 'B'), croppedWebp.blob.size);
            assert.isTrue(webpHeader.startsWith('RIFF') && webpHeader.endsWith('WEBP'));

            const topSample = yield* decodePixel(croppedWebp.blob, { x: 160, y: 40 });
            const [topRed, , topBlue] = topSample.rgba;
            assert.strictEqual(topSample.width, 320);
            assert.strictEqual(topSample.height, 200);
            assert.isAbove(topRed, 180);
            assert.isBelow(topBlue, 80);

            const p3Png = yield* Encoder.transcode(sourceCanvas, { width: 160, mime: 'image/png', colorSpace: 'display-p3', surface: p3Surface, subject: 'wide.png' });
            const pngBytes = new Uint8Array(yield* Effect.promise(() => p3Png.blob.arrayBuffer()));
            assert.deepStrictEqual([...pngBytes.subarray(0, 4)], [0x89, 0x50, 0x4e, 0x47]);
            assert.strictEqual(p3Png.rendition.width, 160);
            assert.strictEqual(p3Png.rendition.height, 120);

            const bottomSample = yield* decodePixel(p3Png.blob, { x: 80, y: 100 });
            const [bottomRed, , bottomBlue] = bottomSample.rgba;
            assert.strictEqual(bottomSample.width, 160);
            assert.strictEqual(bottomSample.height, 120);
            assert.isBelow(bottomRed, 80);
            assert.isAbove(bottomBlue, 180);

            const mismatch = yield* Effect.flip(Encoder.transcode(sourceCanvas, { width: 160, mime: 'image/png', colorSpace: 'srgb', surface: p3Surface, subject: 'mismatch.png' }));
            assert.deepStrictEqual(mismatch.reason, { _tag: 'Unsupported' });
        }, Effect.scoped),
    );
});
