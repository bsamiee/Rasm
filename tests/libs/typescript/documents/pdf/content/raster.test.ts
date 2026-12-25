import { assert, describe, it } from '@effect/vitest';
import { rgb } from '@libpdf/core';
import { Raster } from '@rasm/pdf/content/raster';
import { Effect, Struct } from 'effect';
import { Image } from 'mupdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('page rasters', () => {
    it.effect(
        'draws a page at the resolution and box asked for, and the same pixels from its recording',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 72, height: 36, draw: (page) => page.drawRectangle({ x: 10, y: 10, width: 20, height: 10, color: rgb(1, 0, 0) }) });
            yield* document.use('trim', (pdf) => {
                pdf.findPage(0).put('TrimBox', [10, 10, 30, 20]);
            });
            const [page, recorded] = yield* Effect.all([document.page(0), document.page(0, { recorded: true })]);
            const [whole, replayed, trimmed] = yield* Effect.all([Raster.render(page, { resolution: 144 }), Raster.render(recorded, { resolution: 144 }), Raster.render(page, { resolution: 72, box: 'TrimBox' })]);
            const red = whole.data.reduce((count, sample, index) => count + Number(index % 4 === 1 && sample === 0), 0);
            assert.deepStrictEqual([whole.width, whole.height, whole.resolution, red], [144, 72, { x: 144, y: 144 }, 40 * 20]);
            assert.deepStrictEqual(replayed, whole);
            assert.deepStrictEqual([trimmed.width, trimmed.height, trimmed.x, trimmed.y, [...trimmed.data.subarray(0, 4)]], [20, 10, 10, 16, [255, 0, 0, 255]]);
        }),
    );

    it.effect(
        'reads straight alpha from premultiplied pixels',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 2, height: 1, draw: (page) => page.drawRectangle({ x: 1, y: 0, width: 1, height: 1, color: rgb(1, 0, 0), opacity: 0.5 }) });
            const { data } = yield* Effect.flatMap(document.page(0), (page) => Raster.render(page, { resolution: 72, transparent: true }));
            assert.deepStrictEqual([...data.subarray(0, 7)], [0, 0, 0, 0, 255, 0, 0]);
            assert.closeTo(data.at(-1) ?? 0, 255 / 2, 2);
        }),
    );

    it.effect.each([
        { format: Raster.Format.cases.Png.make({}), components: 3 },
        { format: Raster.Format.cases.Pam.make({ colorSpace: 'CMYK' }), components: 4 },
        { format: Raster.Format.cases.Png.make({ colorSpace: 'Gray' }), components: 1 },
    ])(
        'encodes $format._tag samples of $components components as drawn',
        Effect.fnUntraced(function* ({ format, components }) {
            const document = yield* samplePdf({ width: 4, height: 2, draw: (page) => page.drawRectangle({ x: 0, y: 0, width: 4, height: 2, color: rgb(1, 1, 1) }) });
            const bytes = yield* Effect.flatMap(document.page(0), (page) => Raster.encode(page, { resolution: 72 }, format));
            const pixmap = new Image(bytes).toPixmap();
            assert.deepStrictEqual([pixmap.getWidth(), pixmap.getHeight(), pixmap.getNumberOfComponents(), new Set(pixmap.getPixels())], [4, 2, components, new Set([components === 4 ? 0 : 255])]);
        }),
    );

    it.effect(
        'spends fewer bytes on a JPEG of lower quality',
        Effect.fnUntraced(function* () {
            const page = yield* Effect.flatMap(samplePdf({ lines: ['Compressed body'] }), (document) => document.page(0));
            const [low, high] = yield* Effect.forEach([10, 95], (quality) => Raster.encode(page, { resolution: 72 }, Raster.Format.cases.Jpeg.make({ quality })));
            assert.deepStrictEqual([...(low?.subarray(0, 3) ?? [])], [0xff, 0xd8, 0xff]);
            assert.isBelow(low?.length ?? 0, high?.length ?? 0);
        }),
    );

    it.effect(
        'reads the samples of an image object and refuses another object',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const [image, page] = yield* document.use('objects', (pdf) => [pdf.addStream(Uint8Array.of(255, 0, 0, 0, 0, 255), { Type: 'XObject', Subtype: 'Image', Width: 2, Height: 1, ColorSpace: 'DeviceRGB', BitsPerComponent: 8 }).asIndirect(), pdf.findPage(0).asIndirect()] as const);
            const read = yield* Raster.image(document, image);
            const { reason } = yield* Effect.flip(Raster.image(document, page));
            assert.deepStrictEqual([Struct.pick(read, ['width', 'height']), [...read.data], reason], [{ width: 2, height: 1 }, [255, 0, 0, 255, 0, 0, 255, 255], { _tag: 'Missing' }]);
        }),
    );
});
