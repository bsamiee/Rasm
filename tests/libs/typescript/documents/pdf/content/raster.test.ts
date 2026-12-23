import { assert, describe, it } from '@effect/vitest';
import { rgb } from '@libpdf/core';
import { Raster } from '@rasm/pdf/content/raster';
import { Document } from '@rasm/pdf/document';
import { Effect, Number } from 'effect';
import { Image } from 'mupdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('page rasters', () => {
    it.effect.each([
        { colorSpace: 'RGB', alpha: true, components: 4 },
        { colorSpace: 'CMYK', alpha: false, components: 4 },
        { colorSpace: 'Gray', alpha: false, components: 1 },
    ] as const)(
        'renders a page and its display list into the same $colorSpace pixels',
        Effect.fnUntraced(function* ({ colorSpace, alpha, components }) {
            const document = yield* Document.open(yield* samplePdf({ width: 72, height: 36, draw: (page) => page.drawRectangle({ x: 10, y: 10, width: 20, height: 10, color: rgb(1, 0, 0) }) }));
            const options = { resolution: 144, colorSpace, alpha };
            const [page, list] = yield* Effect.all([Raster.render({ document, index: 0 }, options), Raster.render(yield* Raster.list(document, 0), options)]);
            assert.deepStrictEqual([page.getWidth(), page.getHeight(), page.getNumberOfComponents(), page.getAlpha(), page.getXResolution(), page.getYResolution()], [144, 72, components, Number.Number(alpha), 144, 144]);
            assert.deepStrictEqual(list.getPixels(), page.getPixels());
        }),
    );

    it.effect(
        'reads straight alpha from premultiplied pixels',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ width: 2, height: 1, draw: (page) => page.drawRectangle({ x: 1, y: 0, width: 1, height: 1, color: rgb(1, 0, 0), opacity: 0.5 }) }));
            const { width, height, data } = yield* Raster.render({ document, index: 0 }, { resolution: 72, colorSpace: 'RGB', alpha: true }).pipe(Effect.flatMap((pixmap) => Raster.bitmap(pixmap)));
            assert.deepStrictEqual([width, height, ...data.subarray(0, 7)], [2, 1, 0, 0, 0, 0, 255, 0, 0]);
            assert.closeTo(data.at(-1) ?? 0, 255 / 2, 2);
        }),
    );

    it.effect.each([Raster.Format.cases.Png.make({}), Raster.Format.cases.Pam.make({})])(
        'keeps every pixel in $_tag bytes',
        Effect.fnUntraced(function* (format) {
            const document = yield* Document.open(yield* samplePdf({ width: 40, height: 20, draw: (page) => page.drawRectangle({ x: 5, y: 5, width: 10, height: 10, color: rgb(0, 0.5, 1) }) }));
            const pixmap = yield* Raster.render({ document, index: 0 }, { resolution: 72, colorSpace: 'RGB' });
            const encoded = yield* Raster.encode(pixmap, format);
            const image = yield* Document.acquire(() => new Image(encoded), 'decoded image');
            const decoded = yield* Document.acquire(() => image.toPixmap(), 'decoded pixmap');
            assert.deepStrictEqual([decoded.getWidth(), decoded.getHeight(), decoded.getPixels()], [40, 20, pixmap.getPixels()]);
        }),
    );

    it.effect(
        'spends fewer bytes on a JPEG of lower quality',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ lines: ['Compressed body'] }));
            const pixmap = yield* Raster.render({ document, index: 0 }, { resolution: 72, colorSpace: 'RGB' });
            const [low, high] = yield* Effect.all([Raster.encode(pixmap, Raster.Format.cases.Jpeg.make({ quality: 10 })), Raster.encode(pixmap, Raster.Format.cases.Jpeg.make({ quality: 95 }))]);
            const image = yield* Document.acquire(() => new Image(low), 'decoded image');
            assert.deepStrictEqual([image.getWidth(), image.getHeight()], [612, 792]);
            assert.deepStrictEqual([...low.subarray(0, 3)], [0xff, 0xd8, 0xff]);
            assert.isBelow(low.length, high.length);
        }),
    );

    it.effect(
        'refuses a resolution of zero',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const { _tag } = yield* Raster.render({ document, index: 0 }, { resolution: 0, colorSpace: 'RGB' }).pipe(Effect.flip);
            assert.strictEqual(_tag, 'SchemaError');
        }),
    );
});
