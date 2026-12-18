import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Effect, Number, Option, Result, Schema } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIDE = Schema.Int.check(Schema.isBetween({ minimum: 40, maximum: 200 }));
const GAP = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 12 }));
const SLACK = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 1000 }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('sheet imposition', () => {
    it.prop('fits as many trims as the sheet holds, turned when that holds more', { trim: Schema.Struct({ width: SIDE, height: SIDE }), slack: Schema.Struct({ width: SLACK, height: SLACK }), spacing: Schema.Struct({ bleed: GAP, gutter: GAP, margin: GAP }) }, ({ trim, slack, spacing }) => {
        const { bleed, gutter, margin } = spacing;
        const sheet = { width: trim.width + 2 * (bleed + margin) + slack.width, height: trim.height + 2 * (bleed + margin) + slack.height };
        const fitted = Result.getOrThrow(Imposition.fit(trim, sheet, spacing));
        const upright = Result.getOrThrow(Imposition.fit(trim, sheet, { ...spacing, rotate: false }));
        const turned = Imposition.fit({ width: trim.height, height: trim.width }, sheet, { ...spacing, rotate: false });
        const used = (count: number, side: number) => count * (side + 2 * bleed) + (count - 1) * gutter + 2 * margin;
        assert.isTrue(used(upright.columns, trim.width) <= sheet.width && sheet.width < used(upright.columns + 1, trim.width));
        assert.isTrue(used(upright.rows, trim.height) <= sheet.height && sheet.height < used(upright.rows + 1, trim.height));
        assert.strictEqual(fitted.columns * fitted.rows, Math.max(upright.columns * upright.rows, Result.match(turned, { onFailure: () => 0, onSuccess: ({ columns, rows }) => columns * rows })));
        assert.closeTo(fitted.waste * sheet.width * sheet.height, sheet.width * sheet.height - fitted.columns * fitted.rows * trim.width * trim.height, 1e-6);
    });

    it.for([
        { width: 240, columns: 2 },
        { width: 239.99, columns: 1 },
    ])('fits $columns columns of 100 on a sheet $width wide', ({ width, columns }) => {
        const fitted = Result.getOrThrow(Imposition.fit({ width: 100, height: 100 }, { width, height: 120 }, { bleed: 5, gutter: 10, margin: 5, rotate: false }));
        assert.deepStrictEqual([fitted.columns, fitted.rows], [columns, 1]);
    });

    it('refuses a trim larger than the sheet', () => {
        assert.isTrue(Result.isFailure(Imposition.fit({ width: 500, height: 500 }, { width: 400, height: 400 }, { bleed: 0, gutter: 0, margin: 0 })));
    });

    it.for([
        { name: 'a folio', pages: 4, columns: 2, rows: 1, rotated: false, order: [[2, 3, 4, 1]], turns: [0, 0, 0, 0] },
        { name: 'a folio turned on its sheet', pages: 4, columns: 1, rows: 2, rotated: true, order: [[3, 2, 4, 1]], turns: [1, 1, 3, 3] },
        { name: 'a quarto', pages: 8, columns: 2, rows: 2, rotated: false, order: [[3, 6, 2, 7, 5, 4, 8, 1]], turns: [2, 2, 0, 0, 2, 2, 0, 0] },
        { name: 'an octavo of 11 pages', pages: 11, columns: 4, rows: 2, rotated: false, order: [[11, 6, 7, 10, undefined, 3, 2, undefined, 9, 8, 5, undefined, undefined, 1, 4, undefined]], turns: [2, 2, 2, 2, 0, 0, 0, 0, 2, 2, 2, 2, 0, 0, 0, 0] },
        {
            name: 'two folios of 5 pages',
            pages: 5,
            columns: 2,
            rows: 1,
            rotated: false,
            order: [
                [2, 3, 4, 1],
                [undefined, undefined, undefined, 5],
            ],
            turns: [0, 0, 0, 0, 0, 0, 0, 0],
        },
    ])('orders the pages of $name so that folding brings them in sequence', ({ pages, columns, rows, rotated, order, turns }) => {
        const planned = Result.getOrThrow(Imposition.plan(pages, { columns, rows, rotated, waste: 0 }, 'Folded'));
        assert.deepStrictEqual(
            planned.order.map((cells) => cells.map(({ page }) => page.pipe(Option.map(Number.increment), Option.getOrUndefined))),
            order,
        );
        assert.deepStrictEqual(
            planned.order.flat().map((cell) => cell.turns),
            turns,
        );
        assert.deepStrictEqual([planned.signatures, planned.perSignature, planned.blanks], [order.length, 2 * columns * rows, order.length * 2 * columns * rows - pages]);
    });

    it.for([
        { name: 'three columns', pages: 6, columns: 3 },
        { name: 'one column', pages: 4, columns: 1 },
        { name: 'no pages', pages: 0, columns: 2 },
    ])('refuses to fold $name', ({ pages, columns }) => {
        assert.isTrue(Result.isFailure(Imposition.plan(pages, { columns, rows: 2, rotated: false, waste: 0 }, 'Folded')));
    });

    it.effect.each([
        { name: 'one page in every slot', scheme: Imposition.Scheme.cases.StepAndRepeat.make({ page: 1, layout: { columns: 2, rows: 2, rotated: false, waste: 0 } }), sheets: [{ P2: [0, 200, 0, 200] }] },
        { name: 'pages in reading order', scheme: Imposition.Scheme.cases.NUp.make({ folding: 'Flat', layout: { columns: 2, rows: 2, rotated: false, waste: 0 } }), sheets: [{ P1: [0], P2: [200], P3: [0], P4: [200] }, { P5: [0] }] },
        { name: 'pages for folding', scheme: Imposition.Scheme.cases.NUp.make({ folding: 'Folded', layout: { columns: 2, rows: 1, rotated: false, waste: 0 } }), sheets: [{ P2: [0], P3: [200] }, { P4: [0], P1: [200] }, {}, { P5: [200] }] },
        { name: 'a booklet whose inner leaf creeps toward the spine', scheme: Imposition.Scheme.cases.Booklet.make({ creep: 2 }), sheets: [{ P1: [200] }, { P2: [0] }, { P3: [198] }, { P4: [2], P5: [198] }] },
    ])(
        'imposes $name',
        Effect.fnUntraced(function* ({ scheme, sheets }) {
            const pages = ['P1', 'P2', 'P3', 'P4', 'P5'];
            const source = yield* samplePdf(...pages.map((label) => ({ width: 200, height: 300, lines: [label] })));
            const bytes = yield* Imposition.impose(source, { sheet: { width: 400, height: 600 }, spacing: { bleed: 0, gutter: 0, margin: 0 }, scheme });
            const read = yield* qpdf(bytes);
            const document = yield* Document.open(bytes);
            const placed = yield* Effect.forEach(Document.indices(document), (index) => Effect.map(Text.extract({ document, index }), (layout) => Object.fromEntries(pages.map((label) => [label, layout.search(label).map(([{ bounds }]) => Math.round(bounds.x - 72))] as const).filter(([, slots]) => slots.length > 0))));
            assert.deepStrictEqual([placed, read('pages', 0, 'object', '/MediaBox')], [sheets, [0, 0, 400, 600]]);
        }),
    );

    it.effect(
        'refuses a booklet wider than its sheet',
        Effect.fnUntraced(function* () {
            const error = yield* Imposition.impose(yield* samplePdf({ width: 200, height: 300 }), { sheet: { width: 399, height: 600 }, spacing: { bleed: 0, gutter: 0, margin: 0 }, scheme: Imposition.Scheme.cases.Booklet.make({ creep: 0 }) }).pipe(Effect.flip);
            assert.strictEqual(error._tag, 'SchemaError');
        }),
    );

    it('finds a standard paper in either orientation and weighs one square meter at its grammage', () => {
        const found = ([width, height]: readonly [number, number]) => Option.map(Imposition.paper.find({ width, height }, 1), ({ size, rotated }) => [size.name, rotated]);
        assertSome(found([595.28, 841.89]), ['A4', false]);
        assertSome(found([841.89, 595.28]), ['A4', true]);
        assertNone(found([500, 700]));
        assert.closeTo(Imposition.paper.weight({ width: 7200 / 2.54, height: 7200 / 2.54 }, 80), 80, 1e-9);
    });
});
