import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertSome } from '@effect/vitest/utils';
import { Document } from '@rasm/pdf/document';
import { Navigation, NavigationItem } from '@rasm/pdf/interactive/navigation';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Schema } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const operands = Schema.decodeUnknownSync(Schema.Array(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const at = (page: number, view: typeof Navigation.View.Type) => Navigation.Target.cases.Internal.make({ page, view });

const whole = Navigation.View.cases.Fit.make({});

// --- [TESTS] ---------------------------------------------------------------------------

describe('document navigation', () => {
    it.effect(
        'writes an outline over the one a document holds',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}, {}));
            yield* Navigation.setOutline(document, [NavigationItem.make({ title: 'Former', open: false, children: [] })]);
            const outline = [
                NavigationItem.make({ title: 'Cover', target: at(0, whole), open: true, children: [NavigationItem.make({ title: 'Chapter', target: at(1, whole), open: false, children: [NavigationItem.make({ title: 'Section', open: false, children: [] })] })] }),
                NavigationItem.make({ title: 'Reference', target: Navigation.Target.cases.External.make({ uri: new URL('https://example.com/spec') }), open: false, children: [] }),
            ];
            yield* Navigation.setOutline(document, outline);
            const bytes = yield* Document.save(document);
            const read = yield* qpdf(bytes);
            assert.deepStrictEqual(yield* Document.open(bytes).pipe(Effect.flatMap((saved) => Navigation.outline(saved))), outline);
            assert.deepStrictEqual(
                [
                    ['outlines', 0],
                    ['outlines', 0, 'kids', 0],
                    ['outlines', 1],
                    ['outlines', 2],
                ].map((path) => [read(...path, 'title'), read(...path, 'destpageposfrom1')]),
                [
                    ['Cover', 1],
                    ['Chapter', 2],
                    ['Reference', null],
                    [undefined, undefined],
                ],
            );
        }),
    );

    it.effect.each([
        { view: whole, destination: ['/Fit'] },
        { view: Navigation.View.cases.FitB.make({}), destination: ['/FitB'] },
        { view: Navigation.View.cases.XYZ.make({ left: 72, top: 720, zoom: 1.5 }), destination: ['/XYZ', 72, 72, 1.5] },
        { view: Navigation.View.cases.FitH.make({ top: 100 }), destination: ['/FitH', 692] },
        { view: Navigation.View.cases.FitBH.make({ top: 100 }), destination: ['/FitBH', 692] },
        { view: Navigation.View.cases.FitV.make({ left: 50 }), destination: ['/FitV', 50] },
        { view: Navigation.View.cases.FitBV.make({ left: 50 }), destination: ['/FitBV', 50] },
        { view: Navigation.View.cases.FitR.make({ bounds: Box.make({ x: 10, y: 20, width: 100, height: 200 }) }), destination: ['/FitR', 10, 572, 110, 772] },
    ])(
        'writes $destination in links and outlines',
        Effect.fnUntraced(function* ({ view, destination }) {
            const document = yield* Document.open(yield* samplePdf({}, { height: 792 }));
            const bounds = Box.make({ x: 40, y: 40, width: 100, height: 24 });
            yield* Navigation.link(document, 0, { bounds, target: at(1, view) });
            yield* Navigation.setOutline(document, [NavigationItem.make({ title: 'Place', target: at(1, view), open: false, children: [] })]);
            const bytes = yield* Document.save(document);
            const read = yield* qpdf(bytes);
            const path = ['pages', 0, 'object', '/Annots', 0, '/A', '/D'] as const;
            const linkDestination = operands(read(...path));
            assert.deepStrictEqual([linkDestination.slice(1), read('outlines', 0, 'dest'), read(...path, 0)], [destination, linkDestination, read('pages', 1, 'object')]);
            const [link] = yield* Document.open(bytes).pipe(Effect.flatMap((saved) => Navigation.links(saved, 0)));
            assertDefined(link);
            assert.deepStrictEqual(link.bounds, bounds);
            assertSome(link.target, at(1, view));
        }),
    );

    it.effect(
        'links to an address outside the document',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const target = Navigation.Target.cases.External.make({ uri: new URL('https://example.org/docs') });
            yield* Navigation.link(document, 0, { bounds: Box.make({ x: 40, y: 90, width: 100, height: 24 }), target });
            const bytes = yield* Document.save(document);
            const [link] = yield* Document.open(bytes).pipe(Effect.flatMap((saved) => Navigation.links(saved, 0)));
            assertDefined(link);
            assertSome(link.target, target);
            assert.deepStrictEqual((yield* qpdf(bytes))('pages', 0, 'object', '/Annots', 0, '/A', '/URI'), 'u:https://example.org/docs');
        }),
    );

    it.effect(
        'writes page label ranges',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}, {}, {}));
            yield* Navigation.setLabels(document, [Navigation.Range.make({ start: 0, style: 'RomanLower', prefix: 'p-', first: 1 }), Navigation.Range.make({ start: 2, style: 'Decimal', first: 10 })]);
            const bytes = yield* Document.save(document);
            assert.deepStrictEqual((yield* qpdf(bytes))('pagelabels'), [
                { index: 0, label: { '/S': '/r', '/P': 'u:p-', '/St': 1 } },
                { index: 2, label: { '/S': '/D', '/St': 10 } },
            ]);
        }),
    );

    it.effect(
        'reads page labels from a number tree that holds itself',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}, {}));
            const tree = document.addObject({});
            tree.put('Kids', [document.addObject({ Nums: [0, { S: 'r' }] }), tree, document.addObject({ Nums: [1, { S: 'D', St: 5 }] })]);
            document.getTrailer().get('Root').put('PageLabels', tree);
            assert.deepStrictEqual(yield* Navigation.labels(document), [Navigation.Range.make({ start: 0, style: 'RomanLower' }), Navigation.Range.make({ start: 1, style: 'Decimal', first: 5 })]);
        }),
    );

    it.effect(
        'refuses targets and label ranges the document cannot hold',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const refusals = yield* Effect.all([
                Effect.flip(Navigation.setOutline(document, [NavigationItem.make({ title: 'Parent', open: true, children: [NavigationItem.make({ title: 'Beyond', target: at(1, whole), open: false, children: [] })] })])),
                Effect.flip(Navigation.link(document, 0, { bounds: Box.make({ x: 0, y: 0, width: 9, height: 9 }), target: at(1, whole) })),
                Effect.flip(Navigation.setLabels(document, [{ start: 1, style: 'Decimal' }])),
                Effect.flip(Navigation.setLabels(document, [{ start: 0, style: 'Decimal', first: 0 }])),
                Effect.flip(
                    Navigation.setLabels(document, [
                        { start: 0, style: 'Decimal' },
                        { start: 0, style: 'RomanUpper' },
                    ]),
                ),
            ]);
            assert.deepStrictEqual(
                refusals.map(({ _tag }) => _tag),
                ['NoSuchElementError', 'NoSuchElementError', 'NoSuchElementError', 'SchemaError', 'SchemaError'],
            );
        }),
    );
});
