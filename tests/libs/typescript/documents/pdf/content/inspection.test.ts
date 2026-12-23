import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Inspection } from '@rasm/pdf/content/inspection';
import { Document } from '@rasm/pdf/document';
import { Box } from '@rasm/vector/primitives/box';
import { Cause, Effect, Option } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const painted = Effect.fnUntraced(function* (content: string, resources: (document: PDFDocument) => Record<string, Record<string, unknown>> = () => ({})) {
    const document = yield* Document.create();
    document.insertPage(-1, document.addPage([0, 0, 400, 300], 0, document.addObject(resources(document)), content));
    return document;
});

const image = (document: PDFDocument): PDFObject => document.addStream(new Uint8Array(20 * 10 * 3), { Type: 'XObject', Subtype: 'Image', Width: 20, Height: 10, ColorSpace: 'DeviceRGB', BitsPerComponent: 8 });

// --- [TESTS] ---------------------------------------------------------------------------

describe('page inspection', () => {
    it.effect(
        'finds nothing painted on a blank page',
        Effect.fnUntraced(function* () {
            const inventory = yield* Inspection.inventory(yield* painted(''), 0);
            assertNone(inventory.painted);
            assertNone(inventory.thinnest());
            assert.isFalse(inventory.transparent());
        }),
    );

    it.effect(
        'lists strokes thinner than a width',
        Effect.fnUntraced(function* () {
            const inventory = yield* Inspection.inventory(yield* painted('0.25 w 20 40 m 140 40 l S 2.5 w 20 80 m 140 80 l S'), 0);
            assert.deepStrictEqual(
                [0.25, 0.5, 3].map((width) => inventory.hairlines(width).length),
                [0, 1, 2],
            );
            assertSome(
                Option.map(inventory.thinnest(), ({ width }) => width),
                0.25,
            );
        }),
    );

    it.effect(
        'scales stroke widths and painted bounds by the transform around them',
        Effect.fnUntraced(function* () {
            const [stroked, filled] = yield* Effect.all([painted('2 0 0 2 10 20 cm 3 w 10 10 m 18 15 l S').pipe(Effect.flatMap((document) => Inspection.inventory(document, 0))), painted('2 0 0 2 10 20 cm 0 0 30 40 re f').pipe(Effect.flatMap((document) => Inspection.inventory(document, 0)))]);
            assert.deepStrictEqual(
                stroked.strokes.map(({ width }) => width),
                [6],
            );
            assertSome(filled.painted, Box.make({ x: 10, y: 200, width: 60, height: 80 }));
        }),
    );

    it.effect(
        'calls a page transparent for its lowest painted alpha',
        Effect.fnUntraced(function* () {
            const states = { ExtGState: { Half: { ca: 0.5 }, Quarter: { ca: 0.25 } } };
            const inventory = yield* Inspection.inventory(yield* painted('/Half gs 0 0 10 10 re f /Quarter gs 20 20 10 10 re f', () => states), 0);
            assert.isTrue(inventory.transparent());
            assert.strictEqual(inventory.transparency.alpha, 0.25);
        }),
    );

    it.effect(
        'reads overprint from graphics states, with fill following stroke until set itself',
        Effect.fnUntraced(function* () {
            const overprints = yield* Effect.forEach([{ OP: true, OPM: 1 }, { OP: true, op: false, OPM: 1 }, { OPM: 1 }], (state) =>
                painted('', () => ({ ExtGState: { Printed: state } })).pipe(
                    Effect.flatMap((document) => Inspection.inventory(document, 0)),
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
            const document = yield* painted('', (owner) => {
                const tint = { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [0, 1, 1, 0], N: 1 };
                return { ColorSpace: Object.fromEntries(['PantoneRed', 'All', 'None', 'Cyan'].map((colorant) => [colorant, owner.addObject(['Separation', colorant, 'DeviceCMYK', tint])])) };
            });
            const { spots } = yield* Inspection.inventory(document, 0);
            assert.deepStrictEqual(spots, new Set(['PantoneRed']));
        }),
    );

    it.effect(
        'measures each placement of an image and lists the image once',
        Effect.fnUntraced(function* () {
            const document = yield* painted('q 144 0 0 36 20 120 cm /Im0 Do Q q 72 0 0 72 200 200 cm /Im0 Do Q', (owner) => ({ XObject: { Im0: image(owner) } }));
            const { images: placements } = yield* Inspection.inventory(document, 0);
            const images = yield* Inspection.images(document, 0);
            assert.deepStrictEqual(
                placements.map(({ width, height, resolution }) => ({ width, height, resolution })),
                [
                    { width: 20, height: 10, resolution: { x: 10, y: 20 } },
                    { width: 20, height: 10, resolution: { x: 20, y: 10 } },
                ],
            );
            assert.deepStrictEqual(
                images.map(({ facts: { width, height, bitsPerComponent, components } }) => ({ width, height, bitsPerComponent, components })),
                [{ width: 20, height: 10, bitsPerComponent: 8, components: 3 }],
            );
        }),
    );

    it.effect(
        'reads image objects into pixmaps and refuses other objects',
        Effect.fnUntraced(function* () {
            const document = yield* painted('');
            const pixmap = yield* Inspection.pixmap(document, image(document).asIndirect());
            assert.deepStrictEqual([pixmap.getWidth(), pixmap.getHeight()], [20, 10]);
            const refusal = yield* Inspection.pixmap(document, document.findPage(0).asIndirect()).pipe(Effect.flip);
            assert.isTrue(Cause.isNoSuchElementError(refusal));
        }),
    );

    it.effect(
        'reads inherited page rotation and the page boxes a file declares',
        Effect.fnUntraced(function* () {
            const document = yield* painted('');
            document.findPage(0).delete('Rotate');
            document.getTrailer().get('Root', 'Pages').put('Rotate', 270);
            document.findPage(0).put('TrimBox', [10, 10, 390, 290]);
            const { declared, rotation } = yield* Inspection.page(document, 0);
            assert.deepStrictEqual([rotation, declared], [270, new Set(['MediaBox', 'TrimBox'])]);
        }),
    );
});
