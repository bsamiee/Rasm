import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { PageInventory } from '@rasm/pdf/content/page-inventory';
import { PdfDocument } from '@rasm/pdf/document';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option } from 'effect';
import { ColorSpace, type PDFDocument, Pixmap } from 'mupdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const drawPage = Effect.fnUntraced(function* (content: string, resources: (document: PDFDocument) => Record<string, Record<string, unknown>> = () => ({})) {
    const document = yield* PdfDocument.create;
    yield* document.use('page', (pdf) => pdf.insertPage(-1, pdf.addPage([0, 0, 400, 300], 0, pdf.addObject(resources(pdf)), content)));
    return yield* document.page(0);
});

const IMAGE = { Type: 'XObject', Subtype: 'Image', Width: 20, Height: 10, ColorSpace: 'DeviceRGB', BitsPerComponent: 8 };

const JPEG = new Pixmap(ColorSpace.DeviceRGB, [0, 0, 1, 1], false).asJPEG(80).slice();

// --- [TESTS] ---------------------------------------------------------------------------

describe('page inspection', () => {
    it.effect(
        'finds nothing painted on a blank page that names no resources',
        Effect.fnUntraced(function* () {
            const page = yield* drawPage('');
            yield* page.use((loaded) => loaded.getObject().delete('Resources'));
            const inventory = yield* PageInventory.of(page);
            assertNone(inventory.paintedBounds);
            assertNone(inventory.thinnest);
            assert.isFalse(inventory.hasTransparency);
        }),
    );

    it.effect(
        'lists strokes thinner than a width',
        Effect.fnUntraced(function* () {
            const inventory = yield* Effect.flatMap(drawPage('0.25 w 20 40 m 140 40 l S 2.5 w 20 80 m 140 80 l S'), PageInventory.of);
            assert.deepStrictEqual(
                [0.25, 0.5, 3].map((width) => inventory.hairlines(width).length),
                [0, 1, 2],
            );
            assertSome(
                Option.map(inventory.thinnest, ({ width }) => width),
                0.25,
            );
        }),
    );

    it.effect(
        'scales stroke widths and painted bounds by the transform around them',
        Effect.fnUntraced(function* () {
            const [strokedPage, filledPage] = yield* Effect.all([drawPage('2 0 0 2 10 20 cm 3 w 10 10 m 18 15 l S').pipe(Effect.flatMap(PageInventory.of)), drawPage('2 0 0 2 10 20 cm 0 0 30 40 re f').pipe(Effect.flatMap(PageInventory.of))]);
            assert.deepStrictEqual(
                strokedPage.strokes.map(({ width }) => width),
                [6],
            );
            assertSome(filledPage.paintedBounds, Box.make({ x: 10, y: 200, width: 60, height: 80 }));
        }),
    );

    it.effect(
        'calls a page transparent for its lowest painted alpha',
        Effect.fnUntraced(function* () {
            const states = { ExtGState: { Half: { ca: 0.5 }, Quarter: { ca: 0.25 } } };
            const inventory = yield* Effect.flatMap(
                drawPage('/Half gs 0 0 10 10 re f /Quarter gs 20 20 10 10 re f', () => states),
                PageInventory.of,
            );
            assert.isTrue(inventory.hasTransparency);
            assert.strictEqual(inventory.transparency.alpha, 0.25);
        }),
    );

    it.effect(
        'reads overprint from graphics states, with fill following stroke until set itself',
        Effect.fnUntraced(function* () {
            const overprints = yield* Effect.forEach([{ OP: true, OPM: 1 }, { OP: true, op: false, OPM: 1 }, { OPM: 1 }], (state) =>
                drawPage('', () => ({ ExtGState: { Printed: state } })).pipe(
                    Effect.flatMap(PageInventory.of),
                    Effect.map(({ overprint }) => overprint),
                ),
            );
            assert.deepStrictEqual<unknown>(overprints, [
                { fill: true, stroke: true, modes: new Set([1]) },
                { fill: false, stroke: true, modes: new Set([1]) },
                { fill: false, stroke: false, modes: new Set() },
            ]);
        }),
    );

    it.effect(
        'names spot colorants beside process ones',
        Effect.fnUntraced(function* () {
            const page = yield* drawPage('', (owner) => {
                const tint = { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [0, 1, 1, 0], N: 1 };
                return { ColorSpace: Object.fromEntries(['PantoneRed', 'All', 'None', 'Cyan'].map((colorant) => [colorant, owner.addObject(['Separation', colorant, 'DeviceCMYK', tint])])) };
            });
            const { spotColorants } = yield* PageInventory.of(page);
            assert.deepStrictEqual(spotColorants, new Set(['PantoneRed']));
        }),
    );

    it.effect(
        'measures each placement of an image and hands over the file it was embedded from',
        Effect.fnUntraced(function* () {
            const page = yield* drawPage('q 144 0 0 36 20 120 cm /Im0 Do Q q 72 0 0 72 200 200 cm /Im0 Do Q q 10 0 0 10 0 0 cm /Im1 Do Q', (owner) => ({ XObject: { Im0: owner.addStream(new Uint8Array(20 * 10 * 3), IMAGE), Im1: owner.addRawStream(JPEG, { ...IMAGE, Width: 1, Height: 1, Filter: 'DCTDecode' }) } }));
            const { images } = yield* PageInventory.of(page);
            const originals = yield* Effect.forEach(images, (image) => PageInventory.original(page, image));
            assert.deepStrictEqual(
                images.map(({ width, height, resolution, source }) => [width, height, resolution, Option.getOrUndefined(Option.map(source, ({ resource }) => resource))]),
                [
                    [20, 10, { x: 10, y: 20 }, 'Im0'],
                    [20, 10, { x: 20, y: 10 }, 'Im0'],
                    [1, 1, { x: 7.2, y: 7.2 }, 'Im1'],
                ],
            );
            assert.deepStrictEqual(originals.map(Option.getOrUndefined), [undefined, undefined, { mime: 'image/jpeg', bytes: JPEG }]);
        }),
    );
});
