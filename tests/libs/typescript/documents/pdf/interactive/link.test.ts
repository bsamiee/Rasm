import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertSome } from '@effect/vitest/utils';
import { PdfDocument } from '@rasm/pdf/document';
import { Destination } from '@rasm/pdf/interactive/destination';
import { Link } from '@rasm/pdf/interactive/link';
import { OutlineItem } from '@rasm/pdf/interactive/outline-item';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option, Schema } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const operands = Schema.decodeUnknownSync(Schema.Array(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const toPage = (page: number, view: typeof Destination.View.Type) => Destination.cases.Internal.make({ page, view });

const whole = Destination.View.cases.Fit.make({});

const area = Box.make({ x: 40, y: 40, width: 100, height: 24 });

// --- [TESTS] ---------------------------------------------------------------------------

describe('links', () => {
    it.effect.each([
        { view: whole, destination: ['/Fit'] },
        { view: Destination.View.cases.FitB.make({}), destination: ['/FitB'] },
        { view: Destination.View.cases.XYZ.make({ left: 72, top: 720, zoom: 1.5 }), destination: ['/XYZ', 72, 72, 1.5] },
        { view: Destination.View.cases.FitH.make({ top: 100 }), destination: ['/FitH', 692] },
        { view: Destination.View.cases.FitBH.make({ top: 100 }), destination: ['/FitBH', 692] },
        { view: Destination.View.cases.FitV.make({ left: 50 }), destination: ['/FitV', 50] },
        { view: Destination.View.cases.FitBV.make({ left: 50 }), destination: ['/FitBV', 50] },
        { view: Destination.View.cases.FitR.make({ bounds: Box.make({ x: 10, y: 20, width: 100, height: 200 }) }), destination: ['/FitR', 10, 572, 110, 772] },
    ])(
        'writes $destination in links and outlines',
        Effect.fnUntraced(function* ({ view, destination }) {
            const document = yield* samplePdf({}, { height: 792 });
            yield* Effect.flatMap(document.page(0), (page) => Link.add(page, { bounds: area, destination: toPage(1, view) }));
            yield* OutlineItem.write(document, [OutlineItem.make({ title: 'Place', destination: toPage(1, view), open: false, children: [] })]);
            const bytes = yield* document.save();
            const read = yield* readWithQpdf(bytes);
            const path = ['pages', 0, 'object', '/Annots', 0, '/A', '/D'] as const;
            const linkDestination = operands(read(...path));
            assert.deepStrictEqual([linkDestination.slice(1), read('outlines', 0, 'dest'), read(...path, 0)], [destination, linkDestination, read('pages', 1, 'object')]);
            const [link] = yield* Effect.flatMap(PdfDocument.open(bytes), (saved) => saved.page(0)).pipe(Effect.flatMap(Link.list));
            assertDefined(link);
            assert.deepStrictEqual(link.bounds, area);
            assertSome(link.destination, toPage(1, view));
        }),
    );

    it.effect(
        'removes the links a predicate picks, and refuses one to a page the document lacks',
        Effect.fnUntraced(function* () {
            const page = yield* Effect.flatMap(samplePdf({}), (document) => document.page(0));
            const addresses = ['https://example.org/old', 'https://example.org/kept'].map((address) => Destination.cases.External.make({ uri: new URL(address) }));
            yield* Effect.forEach(addresses, (destination) => Link.add(page, { bounds: area, destination }));
            const removed = yield* Link.remove(page, ({ destination }) => Option.exists(destination, (target) => Destination.guards.External(target) && target.uri.pathname === '/old'));
            const { reason } = yield* Effect.flip(Link.add(page, { bounds: area, destination: toPage(1, whole) }));
            const read = yield* readWithQpdf(page.document);
            assert.deepStrictEqual([removed, reason, [0, 1].map((index) => read('pages', 0, 'object', '/Annots', index, '/A', '/URI'))], [1, { _tag: 'Missing' }, ['u:https://example.org/kept', undefined]]);
        }),
    );
});
