import { assert, describe, it } from '@effect/vitest';
import { ops, PDF, PdfDict, PdfNumber, rgb } from '@libpdf/core';
import { Comparison } from '@rasm/pdf/comparison';
import { Inspection } from '@rasm/pdf/content/inspection';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { Raster } from '@rasm/pdf/content/raster';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Cause, Effect, Number, Option, Stream } from 'effect';
import { ColorSpace, Font, Matrix, Path, Pixmap, StrokeState } from 'mupdf';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG_MAGIC = [0x89, 0x50, 0x4e, 0x47] as const;
const JPEG_MAGIC = [0xff, 0xd8, 0xff] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildPaintedPdf = Effect.promise(() => {
    const pdf = PDF.create();
    const page = pdf.addPage({ width: 400, height: 300 });
    page.drawRectangle({ x: 20, y: 20, width: 60, height: 40, color: rgb(0.2, 0.4, 0.8) });
    page.drawLine({ start: { x: 100, y: 50 }, end: { x: 200, y: 50 }, thickness: 0.2, color: rgb(0, 0, 0) });
    page.drawLine({ start: { x: 100, y: 80 }, end: { x: 200, y: 80 }, thickness: 2.5, color: rgb(0, 0, 0) });
    page.drawRectangle({ x: 220, y: 100, width: 80, height: 60, color: rgb(1, 0, 0), opacity: 0.5 });
    page.drawText('Inspected', { x: 20, y: 240, size: 14, color: rgb(0, 0, 0) });
    return pdf.save();
});

const encodeTinyPng = Document.acquire(() => new Pixmap(ColorSpace.DeviceRGB, [0, 0, 20, 10], false), 'test pixmap').pipe(
    Effect.map((pixmap) => {
        pixmap.clear(180);
        return pixmap.asPNG();
    }),
    Effect.scoped,
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('mupdf nullable strokeState patch guard and Inspection inventory', () => {
    it.effect(
        'accepts null strokeState in Path.getBounds and Text.getBounds for fill bounds vs expanded stroke bounds',
        Effect.fnUntraced(function* () {
            const mupdf = yield* Document.mupdf;
            const path = yield* Document.acquire(() => new Path(), 'test path');
            path.moveTo(10, 20);
            path.lineTo(110, 20);
            path.lineTo(110, 70);
            path.lineTo(10, 70);
            path.closePath();

            const fillBounds = path.getBounds(null, Matrix.identity);
            const strokeState = yield* Document.acquire(() => new StrokeState({ lineCap: 'Butt', lineJoin: 'Miter', lineWidth: 10, miterLimit: 10 }), 'test stroke state');
            const strokeBounds = path.getBounds(strokeState, Matrix.identity);

            assert.deepStrictEqual(fillBounds, [10, 20, 110, 70]);
            assert.deepStrictEqual(strokeBounds, [5, 15, 115, 75]);

            const text = yield* Document.acquire(() => new mupdf.Text(), 'test text');
            const font = yield* Document.acquire(() => new Font('Helvetica'), 'test font');
            text.showString(font, [12, 0, 0, -12, 50, 100], 'Hi');
            const textFillBounds = text.getBounds(null, Matrix.identity);
            const textStrokeBounds = text.getBounds(strokeState, Matrix.identity);

            assert.isAbove(textFillBounds[2] - textFillBounds[0], 0);
            assert.isBelow(textStrokeBounds[0], textFillBounds[0]);
            assert.isAbove(textStrokeBounds[2], textFillBounds[2]);
        }),
    );

    it.effect(
        'inventories painted bounds, hairlines, thinnest stroke, transparency, overprint, spot colors, and image DPI',
        Effect.fnUntraced(function* () {
            const base = yield* buildPaintedPdf;
            const png = yield* encodeTinyPng;

            const withImage = yield* Effect.promise(async () => {
                const pdf = await PDF.load(base);
                const page = pdf.getPage(0);
                const embedded = pdf.embedPng(png);
                page?.drawImage(embedded, { x: 20, y: 120, width: 144, height: 72 });
                return pdf.save();
            });

            const enriched = yield* Document.open(withImage).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        const pageObj = doc.findPage(0);
                        const resources = pageObj.get('Resources');
                        const extGState = resources.get('ExtGState').isDictionary() ? resources.get('ExtGState') : doc.newDictionary();
                        extGState.put('GSOverprint', doc.addObject({ Type: 'ExtGState', OP: true, op: true, OPM: 1 }));
                        resources.put('ExtGState', extGState);
                        const colorSpace = resources.get('ColorSpace').isDictionary() ? resources.get('ColorSpace') : doc.newDictionary();
                        colorSpace.put('CSSpot', [doc.newName('Separation'), doc.newName('PantoneRed'), doc.newName('DeviceCMYK'), { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [0, 1, 1, 0], N: 1 }]);
                        colorSpace.put('CSAll', [doc.newName('Separation'), doc.newName('All'), doc.newName('DeviceCMYK'), { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [1, 1, 1, 1], N: 1 }]);
                        resources.put('ColorSpace', colorSpace);
                    }),
                ),
                Effect.flatMap((doc) => Document.save(doc)),
                Effect.scoped,
            );

            const [inv, images] = yield* Document.open(enriched).pipe(
                Effect.flatMap((doc) => Effect.all([Inspection.inventory(doc, 0), Inspection.images(doc, 0)])),
                Effect.scoped,
            );

            assert.strictEqual(inv.hairlines(0.5).length, 1);
            const thinnestWidth = Option.map(inv.thinnest(), ({ width }) => width);
            assert.isTrue(Option.isSome(thinnestWidth));
            assert.closeTo(
                Option.getOrElse(thinnestWidth, () => -1),
                0.2,
                1e-4,
            );

            assert.isTrue(inv.transparent());
            assert.closeTo(inv.transparency.alpha, 0.5, 1e-3);

            assert.isTrue(inv.overprint.fill);
            assert.isTrue(inv.overprint.stroke);
            assert.isTrue(inv.overprint.modes.has(1));

            assert.deepStrictEqual([...inv.spots], ['PantoneRed']);
            assert.isTrue(Option.isSome(inv.painted));

            assert.strictEqual(inv.images.length, 1);
            assert.strictEqual(inv.images[0]?.width, 20);
            assert.strictEqual(inv.images[0]?.height, 10);
            assert.closeTo(inv.images[0]?.resolution.x ?? 0, 10, 1e-3);
            assert.closeTo(inv.images[0]?.resolution.y ?? 0, 10, 1e-3);

            assert.strictEqual(images.length, 1);
            assert.strictEqual(images[0]?.facts.width, 20);
        }),
    );
});

describe('Raster colorspaces, premultiplied-to-straight LUT, and encoding', () => {
    it.effect.each([
        { colorSpace: 'Gray' as const, alpha: false, components: 1 },
        { colorSpace: 'RGB' as const, alpha: false, components: 3 },
        { colorSpace: 'RGB' as const, alpha: true, components: 4 },
        { colorSpace: 'BGR' as const, alpha: false, components: 3 },
        { colorSpace: 'CMYK' as const, alpha: false, components: 4 },
        { colorSpace: 'Lab' as const, alpha: false, components: 3 },
    ])(
        'renders $colorSpace (alpha=$alpha) with $components components at 144 DPI',
        Effect.fnUntraced(function* ({ colorSpace, alpha, components }) {
            const bytes = yield* Fixtures.singlePage('Color test', { width: 72, height: 72 });
            const info = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Raster.render({ document: doc, index: 0 }, { resolution: 144, colorSpace, alpha })),
                Effect.flatMap((pixmap) =>
                    Effect.acquireRelease(
                        Effect.sync(() => pixmap.getColorSpace()),
                        (space) => Effect.sync(() => space?.destroy()),
                    ).pipe(
                        Effect.map((space) => ({
                            width: pixmap.getWidth(),
                            height: pixmap.getHeight(),
                            components: pixmap.getNumberOfComponents(),
                            space: space?.getType(),
                            alpha: pixmap.getAlpha() !== 0,
                            resolution: [pixmap.getXResolution(), pixmap.getYResolution()],
                        })),
                    ),
                ),
                Effect.scoped,
            );
            assert.deepStrictEqual(info, { width: 144, height: 144, components, space: colorSpace, alpha, resolution: [144, 144] });
        }),
    );

    it.effect(
        'unpremultiplies semi-transparent pixels cleanly and maps alpha=0 without NaN in Raster.bitmap',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([
                {
                    width: 100,
                    height: 100,
                    draw: (page) => {
                        page.drawRectangle({ x: 50, y: 0, width: 50, height: 100, color: rgb(1, 0, 0), opacity: 0.5 });
                    },
                },
            ]);
            const bmp = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Raster.render({ document: doc, index: 0 }, { resolution: 72, colorSpace: 'RGB', alpha: true })),
                Effect.flatMap(Raster.bitmap),
                Effect.scoped,
            );

            assert.strictEqual(bmp.width, 100);
            assert.strictEqual(bmp.height, 100);

            const emptyPixelAt = (50 * bmp.width + 10) * 4;
            assert.deepStrictEqual(Array.from(bmp.data.subarray(emptyPixelAt, emptyPixelAt + 4)), [0, 0, 0, 0]);

            const redPixelAt = (50 * bmp.width + 75) * 4;
            const [r, g, b, a] = bmp.data.subarray(redPixelAt, redPixelAt + 4);
            assert.isAtLeast(r ?? 0, 245);
            assert.strictEqual(g, 0);
            assert.strictEqual(b, 0);
            assert.isTrue(Number.between(a ?? 0, { minimum: 120, maximum: 136 }));
        }),
    );

    it.effect(
        'encodes pixmaps to PNG, JPEG, and PAM with valid headers',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.singlePage('Encode test', { width: 72, height: 72 });
            const encoded = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Raster.render({ document: doc, index: 0 }, { resolution: 72, colorSpace: 'RGB' })),
                Effect.flatMap((pixmap) =>
                    Effect.all({
                        png: Raster.encode(pixmap, Raster.Format.cases.Png.make({})),
                        jpeg: Raster.encode(pixmap, Raster.Format.cases.Jpeg.make({ quality: 85 })),
                        pam: Raster.encode(pixmap, Raster.Format.cases.Pam.make({})),
                    }),
                ),
                Effect.scoped,
            );
            assert.deepStrictEqual(Array.from(encoded.png.subarray(0, 4)), [...PNG_MAGIC]);
            assert.deepStrictEqual(Array.from(encoded.jpeg.subarray(0, 3)), [...JPEG_MAGIC]);
            assert.strictEqual(new TextDecoder('ascii').decode(encoded.pam.subarray(0, 3)), 'P7\n');
        }),
    );
});

describe('Text extraction, Geometric XY-cut ordering, and Layout.search', () => {
    it.effect(
        'orders multi-column blocks by stream order under Content and left-to-right under Geometric XY-cut',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([
                {
                    width: 600,
                    height: 300,
                    lines: [
                        { text: 'RightColumnTop', x: 360, y: 214, size: 12 },
                        { text: 'RightColumnBottom', x: 360, y: 196, size: 12 },
                        { text: 'LeftColumnTop', x: 40, y: 220, size: 12 },
                        { text: 'LeftColumnBottom', x: 40, y: 202, size: 12 },
                    ],
                },
            ]);
            const [contentLayout, geometricLayout] = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Effect.all([Text.extract({ document: doc, index: 0 }, { order: 'Content' }), Text.extract({ document: doc, index: 0 }, { order: 'Geometric' })])),
                Effect.scoped,
            );
            const contentText = contentLayout.text();
            const geometricText = geometricLayout.text();
            assert.deepStrictEqual(contentText.match(/(?:Right|Left)Column(?:Top|Bottom)/gu), ['RightColumnTop', 'RightColumnBottom', 'LeftColumnTop', 'LeftColumnBottom']);
            assert.deepStrictEqual(geometricText.match(/(?:Right|Left)Column(?:Top|Bottom)/gu), ['LeftColumnTop', 'LeftColumnBottom', 'RightColumnTop', 'RightColumnBottom']);
        }),
    );

    it.effect(
        'searches text with case sensitivity, ignoreCase, ignoreDiacritics, and RegExp queries',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([
                {
                    lines: [
                        { text: 'Cafe summary and RESUME 2026', x: 72, y: 700, size: 12 },
                        { text: 'Invoice #4291 due', x: 72, y: 670, size: 12 },
                    ],
                },
            ]);
            const layout = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Text.extract({ document: doc, index: 0 })),
                Effect.scoped,
            );

            assert.strictEqual(layout.search('resume').length, 0);
            assert.strictEqual(layout.search('resume', { ignoreCase: true }).length, 1);
            assert.strictEqual(layout.search('caf\u00E9', { ignoreCase: true, ignoreDiacritics: true }).length, 1);
            assert.strictEqual(layout.search(/#\d{4}/u).length, 1);

            const html = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Text.write(doc, 'html')),
                Effect.scoped,
            );
            assert.include(html, 'Invoice');
        }),
    );
});

describe('OptionalContent lifecycle and Comparison diffs', () => {
    it.effect(
        'creates, lists, toggles, rejects out-of-range configs, and flattens optional content groups',
        Effect.fnUntraced(function* () {
            const base = yield* Fixtures.singlePage('Base layer');
            const withLayerBytes = yield* Document.open(base).pipe(
                Effect.tap((doc) => OptionalContent.create(doc, { name: 'Watermark', visible: true, intent: 'View' })),
                Effect.tap((doc) => OptionalContent.create(doc, { name: 'Guides', visible: false, intent: 'Design' })),
                Effect.flatMap((doc) => Document.save(doc)),
                Effect.scoped,
            );

            const lifecycle = yield* Document.open(withLayerBytes).pipe(
                Effect.flatMap((doc) =>
                    Effect.gen(function* () {
                        const initialGroups = yield* OptionalContent.groups(doc);
                        const panel = yield* OptionalContent.panel(doc, 0);
                        yield* OptionalContent.setVisible(doc, 0, false);
                        const afterToggle = yield* OptionalContent.groups(doc);
                        const badConfig = yield* OptionalContent.select(doc, 99).pipe(Effect.flip);
                        const flattened = yield* OptionalContent.flatten(doc);
                        const afterFlatten = yield* OptionalContent.groups(doc);
                        return { initialGroups, panel, afterToggle, badConfig, flattened, afterFlatten };
                    }),
                ),
                Effect.scoped,
            );

            assert.deepStrictEqual(
                lifecycle.initialGroups.map(({ name, visible }) => ({ name, visible })),
                [
                    { name: 'Watermark', visible: true },
                    { name: 'Guides', visible: false },
                ],
            );
            assert.strictEqual(lifecycle.panel.length, 2);
            assert.isFalse(lifecycle.afterToggle[0]?.visible);
            assert.isTrue(Cause.isNoSuchElementError(lifecycle.badConfig));
            assert.strictEqual(lifecycle.flattened.groups, 2);
            assert.deepStrictEqual(lifecycle.afterFlatten, []);
        }),
    );

    it.effect(
        'detects text replacements, pixel diff regions, resized pages, and structural patches in Comparison',
        Effect.fnUntraced(function* () {
            const beforeBytes = yield* Fixtures.buildPdf([
                {
                    width: 200,
                    height: 200,
                    lines: [{ text: 'Alpha Beta Gamma', x: 20, y: 160, size: 14 }],
                    draw: (page) => {
                        page.drawRectangle({ x: 20, y: 20, width: 40, height: 40, color: rgb(0, 0, 0) });
                    },
                },
            ]);
            const afterBytes = yield* Fixtures.buildPdf([
                {
                    width: 200,
                    height: 200,
                    lines: [{ text: 'Alpha Delta Gamma', x: 20, y: 160, size: 14 }],
                    draw: (page) => {
                        page.drawRectangle({ x: 20, y: 20, width: 40, height: 40, color: rgb(0, 0, 0) });
                        page.drawRectangle({ x: 120, y: 20, width: 40, height: 40, color: rgb(1, 0, 0) });
                    },
                },
            ]);
            const resizedBytes = yield* Fixtures.buildPdf([{ width: 300, height: 200 }]);

            const result = yield* Effect.all([Document.open(beforeBytes), Document.open(afterBytes), Document.open(resizedBytes)]).pipe(
                Effect.flatMap(([before, after, resized]) =>
                    Effect.all({
                        sameText: Comparison.text(before, before),
                        diffText: Comparison.text(before, after),
                        samePixels: Stream.runCollect(Comparison.pixels(before, before, { resolution: 72 })),
                        diffPixels: Stream.runCollect(Comparison.pixels(before, after, { resolution: 72 })),
                        resizedPixels: Stream.runCollect(Comparison.pixels(before, resized, { resolution: 72 })),
                        sameStruct: Comparison.structure(before, before),
                        diffStruct: Comparison.structure(before, after),
                    }),
                ),
                Effect.scoped,
            );

            assert.deepStrictEqual(result.sameText, []);
            assert.deepStrictEqual(
                result.diffText.filter(Comparison.Change.guards.Replaced).map(({ before, after }) => ({
                    before: before.map(({ page, words }) => ({ page, words: words.map(({ text }) => text) })),
                    after: after.map(({ page, words }) => ({ page, words: words.map(({ text }) => text) })),
                })),
                [{ before: [{ page: 0, words: ['Beta'] }], after: [{ page: 0, words: ['Delta'] }] }],
            );
            assert.strictEqual(result.diffText.length, 1);

            const samePage = result.samePixels.find(Comparison.PageDifference.guards.Compared);
            assert.isDefined(samePage);
            assert.strictEqual(samePage.mismatched, 0);
            assert.deepStrictEqual(samePage.regions, []);

            const diffPage = result.diffPixels.find(Comparison.PageDifference.guards.Compared);
            assert.isDefined(diffPage);
            assert.isAbove(diffPage.mismatched, 0);
            assert.isAbove(diffPage.regions.length, 0);

            const resizedPage = result.resizedPixels.find(Comparison.PageDifference.guards.Resized);
            assert.isDefined(resizedPage);
            assert.strictEqual(resizedPage.sizes.before.width, 200);
            assert.strictEqual(resizedPage.sizes.after.width, 300);

            assert.deepStrictEqual(result.sameStruct.differences, []);
            assert.isAbove(result.diffStruct.differences.length, 0);
        }),
    );

    it.effect(
        'ignores marked-content BDC wrappers without disturbing text extraction',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([
                {
                    width: 200,
                    height: 100,
                    draw: (page) => {
                        page.drawOperators([ops.beginMarkedContentProps('P', PdfDict.of({ MCID: PdfNumber.of(0) }))]);
                        page.drawText('TaggedCheck', { x: 20, y: 50, size: 12, color: rgb(0, 0, 0) });
                        page.drawOperators([ops.endMarkedContent()]);
                    },
                },
            ]);
            const extracted = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Text.extract({ document: doc, index: 0 })),
                Effect.map((layout) => layout.text().trim()),
                Effect.scoped,
            );
            assert.strictEqual(extracted, 'TaggedCheck');
        }),
    );
});
