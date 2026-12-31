import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { rgb } from '@libpdf/core';
import { Raster } from '@rasm/pdf/content/raster';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import type { PdfDocument } from '@rasm/pdf/document';
import type { PdfError } from '@rasm/pdf/errors';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Number, Option, Record, Result, Schema, Stream } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

const LABELS = ['P1', 'P2', 'P3', 'P4', 'P5'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const GAP = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 12 }));
const SIDE = Schema.Int.check(Schema.isBetween({ minimum: 40, maximum: 200 }));
const SLACK = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 1000 }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const corners = (document: PdfDocument) =>
    Stream.runCollect(
        document.pages((page) =>
            Effect.map(TextLayout.of(page), (layout) =>
                Record.filter(
                    Record.fromIterableWith(LABELS, (label) => [label, layout.search(label).map(([{ upperLeft }]) => upperLeft)]),
                    Array.isReadonlyArrayNonEmpty,
                ),
            ),
        ),
    );

const outcome = Result.match({ onFailure: ({ reason }: PdfError) => reason._tag, onSuccess: () => 'Accepted' });

// --- [TESTS] ---------------------------------------------------------------------------

describe('sheet imposition', () => {
    it.prop(
        'fits as many trims as the sheet holds, turned when allowed and holding more',
        { trim: Schema.Struct({ width: SIDE, height: SIDE }), slack: Schema.Struct({ width: SLACK, height: SLACK }), spacing: Schema.Struct({ bleed: GAP, gutter: GAP, margin: GAP }), rotate: Schema.Boolean },
        ({ trim, slack, spacing, rotate }) => {
            const { bleed, gutter, margin } = spacing;
            const sheet = { width: trim.width + 2 * (bleed + margin) + slack.width, height: trim.height + 2 * (bleed + margin) + slack.height };
            const layout = Result.getOrThrow(Imposition.fit(trim, sheet, { ...spacing, rotate }));
            const holds = (side: number, available: number) => Array.range(1, Math.floor(available / side)).filter((count) => count * (side + 2 * bleed) + (count - 1) * gutter + 2 * margin <= available).length;
            const upright = [holds(trim.width, sheet.width), holds(trim.height, sheet.height)];
            const rotatedCounts = [holds(trim.height, sheet.width), holds(trim.width, sheet.height)];
            const counts = rotate && Number.multiplyAll(rotatedCounts) > Number.multiplyAll(upright) ? rotatedCounts : upright;
            assert.deepStrictEqual([layout.columns, layout.rows], counts);
            assert.closeTo(layout.waste * sheet.width * sheet.height, sheet.width * sheet.height - layout.columns * layout.rows * trim.width * trim.height, 1e-6);
        },
    );

    it('refuses a trim larger than the sheet', () => {
        assert.strictEqual(outcome(Imposition.fit({ width: 500, height: 500 }, { width: 400, height: 400 }, { bleed: 0, gutter: 0, margin: 0 })), 'Invalid');
    });

    it.for([
        { name: 'a folio turned on its sheet', pages: 4, columns: 1, rows: 2, rotated: true, order: [[3, 2, 4, 1]], turns: [1, 1, 3, 3] },
        { name: 'a sheet folded twice across and once along', pages: 16, columns: 2, rows: 4, rotated: false, order: [[3, 14, 6, 11, 7, 10, 2, 15, 13, 4, 12, 5, 9, 8, 16, 1]], turns: [2, 2, 0, 0, 2, 2, 0, 0, 2, 2, 0, 0, 2, 2, 0, 0] },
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
        assert.deepStrictEqual([planned.signatures, planned.pagesPerSignature, planned.blanks], [order.length, 2 * columns * rows, order.length * 2 * columns * rows - pages]);
    });

    it.for([
        { name: 'three columns', pages: 6, columns: 3, rule: 'power of 2' },
        { name: 'one column', pages: 4, columns: 1, rule: 'greater than or equal to 2' },
        { name: 'no pages', pages: 0, columns: 2, rule: 'greater than 0' },
    ])('refuses to fold $name by a rule of its own', ({ pages, columns, rule }) => {
        const { reason, cause } = Result.getOrThrow(Result.flip(Imposition.plan(pages, { columns, rows: 2, rotated: false, waste: 0 }, 'Folded')));
        assertInstanceOf(cause, Error);
        assert.deepStrictEqual(reason, { _tag: 'Invalid' });
        assert.include(cause.message, rule);
    });

    it.effect.each([
        {
            name: 'one page in every slot',
            scheme: Imposition.Scheme.cases.StepAndRepeat.make({ page: 1, layout: { columns: 2, rows: 2, rotated: false, waste: 0 } }),
            sheets: [
                {
                    P2: [
                        [0, 0],
                        [200, 0],
                        [0, 300],
                        [200, 300],
                    ],
                },
            ],
        },
        { name: 'pages in reading order', scheme: Imposition.Scheme.cases.NUp.make({ folding: 'Flat', layout: { columns: 2, rows: 2, rotated: false, waste: 0 } }), sheets: [{ P1: [[0, 0]], P2: [[200, 0]], P3: [[0, 300]], P4: [[200, 300]] }, { P5: [[0, 0]] }] },
        { name: 'pages for folding', scheme: Imposition.Scheme.cases.NUp.make({ folding: 'Folded', layout: { columns: 2, rows: 1, rotated: false, waste: 0 } }), sheets: [{ P2: [[0, 150]], P3: [[200, 150]] }, { P4: [[0, 150]], P1: [[200, 150]] }, {}, { P5: [[200, 150]] }] },
        { name: 'a booklet whose inner leaf creeps toward the spine', scheme: Imposition.Scheme.cases.Booklet.make({ creep: 2 }), sheets: [{ P1: [[200, 150]] }, { P2: [[0, 150]] }, { P3: [[198, 150]] }, { P4: [[2, 150]], P5: [[198, 150]] }] },
    ])(
        'imposes $name',
        Effect.fnUntraced(function* ({ scheme, sheets }) {
            const source = yield* samplePdf(...LABELS.map((label) => ({ width: 200, height: 300, lines: [label] })));
            const [{ P1: [origin] = [] } = {}] = yield* corners(source);
            const imposed = yield* Imposition.make({ sheet: { width: 400, height: 600 }, spacing: { bleed: 0, gutter: 0, margin: 0 }, scheme }).impose(source);
            const read = yield* readWithQpdf(imposed);
            const positions = (yield* corners(imposed)).map(Record.map((points) => points.map(({ x, y }) => [Math.round(x - (origin?.x ?? 0)), Math.round(y - (origin?.y ?? 0))])));
            assert.deepStrictEqual<unknown>([positions, read('pages', 0, 'object', '/MediaBox')], [sheets, [0, 0, 400, 600]]);
        }),
    );

    it.effect(
        'turns the pages of a rotated layout so that each spread reads across its fold',
        Effect.fnUntraced(function* () {
            const source = yield* samplePdf(...LABELS.slice(0, 4).map((label) => ({ width: 200, height: 300, lines: [label] })));
            const scheme = Imposition.Scheme.cases.NUp.make({ folding: 'Folded', layout: { columns: 1, rows: 2, rotated: true, waste: 0 } });
            const imposed = yield* Imposition.make({ sheet: { width: 300, height: 400 }, spacing: { bleed: 0, gutter: 0, margin: 0 }, scheme }).impose(source);
            const [[{ P1: [origin] = [] } = {}], sheets] = yield* Effect.all([corners(source), corners(imposed)]);
            const { x, y } = origin ?? Point.zero;
            const expected = [
                { P2: { x: y, y: 400 - x }, P3: { x: y, y: 200 - x } },
                { P1: { x: 300 - y, y: 200 + x }, P4: { x: 300 - y, y: x } },
            ];
            const rounded = Record.map((point: { readonly x: number; readonly y: number }) => [Math.round(point.x), Math.round(point.y)]);
            assert.deepStrictEqual(
                sheets.map((sheet) => rounded(Record.getSomes(Record.map(sheet, Array.head)))),
                expected.map(rounded),
            );
        }),
    );

    it.effect.each([
        { name: 'a booklet', scheme: Imposition.Scheme.cases.Booklet.make({ creep: 0 }) },
        { name: 'a layout', scheme: Imposition.Scheme.cases.NUp.make({ folding: 'Folded', layout: { columns: 2, rows: 1, rotated: false, waste: 0 } }) },
    ])(
        'refuses $name wider than its sheet',
        Effect.fnUntraced(function* ({ scheme }) {
            const document = yield* samplePdf({ width: 200, height: 300 });
            const outcomes = yield* Effect.forEach([400, 399], (width) => Effect.match(Imposition.make({ sheet: { width, height: 600 }, spacing: { bleed: 0, gutter: 0, margin: 0 }, scheme }).impose(document), { onFailure: ({ reason }) => reason._tag, onSuccess: ({ indices }) => indices.length }));
            assert.deepStrictEqual(outcomes, [2, 'Invalid']);
        }),
    );

    it.effect(
        'turns a page rotated in its source upright, clipped to its bleed',
        Effect.fnUntraced(function* () {
            const source = yield* samplePdf({ width: 300, height: 200, lines: ['Turned'], draw: (page) => page.drawRectangle({ x: 0, y: 0, width: 300, height: 200, color: rgb(1, 0, 0) }) });
            yield* source.use('boxes', (pdf) => {
                pdf.findPage(0).put('Rotate', 90);
                pdf.findPage(0).put('TrimBox', [50, 50, 250, 150]);
            });
            const layout = { columns: 1, rows: 1, rotated: false, waste: 0 };
            const imposed = yield* Imposition.make({ sheet: { width: 200, height: 300 }, spacing: { bleed: 10, gutter: 0, margin: 0 }, scheme: Imposition.Scheme.cases.StepAndRepeat.make({ page: 0, layout }) }).impose(source);
            const { data } = yield* Effect.flatMap(imposed.page(0), (page) => Raster.render(page, { resolution: 72 }));
            const red = Array.range(0, 299).flatMap((y) => Array.range(0, 199).flatMap((x) => (data[(y * 200 + x) * 4 + 1] === 0 ? [{ x, y }] : [])));
            const area = Option.getOrThrow(Box.unionAll(red.map(({ x, y }) => Box.make({ x, y, width: 1, height: 1 }))));
            assert.deepStrictEqual(area, Box.make({ x: 40, y: 40, width: 120, height: 220 }));
        }),
    );
});
