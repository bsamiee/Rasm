import { assert, describe, it } from '@effect/vitest';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { Document } from '@rasm/pdf/document';
import { Annotations } from '@rasm/pdf/interactive/annotations';
import { Forms } from '@rasm/pdf/interactive/forms';
import { Navigation } from '@rasm/pdf/interactive/navigation';
import { Attachments } from '@rasm/pdf/interchange/attachments';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { HiddenInformation } from '@rasm/pdf/protection/hidden-information';
import { Box } from '@rasm/vector/primitives/box';
import { Effect } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOUNDS = Box.make({ x: 50, y: 50, width: 120, height: 24 });
const FOUND = new Map<typeof HiddenInformation.Category.Type, number>([
    ['Metadata', 2],
    ['Attachments', 1],
    ['Scripts', 1],
    ['Comments', 1],
    ['FormFields', 1],
    ['Bookmarks', 1],
    ['Links', 1],
    ['Thumbnails', 1],
    ['PrivateData', 1],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const laden = Effect.gen(function* () {
    const document = yield* Document.open(yield* Forms.create(yield* samplePdf({}), [Forms.FieldSpec.Text({ name: 'note', widgets: [{ page: 0, bounds: BOUNDS }] })]));
    yield* Metadata.write(document, { info: { Title: 'Hidden' } });
    yield* Attachments.add(document, { name: 'secret.txt', media: new MIMEType('text/plain'), bytes: new Uint8Array([1]) });
    yield* Annotations.add(document, { page: 0 }, Annotations.Annotation.cases.Text.make({ rect: BOUNDS, contents: 'Review note' }));
    yield* Navigation.setOutline(document, [Navigation.Item.make({ title: 'Chapter', target: Navigation.Target.cases.Internal.make({ page: 0, view: Navigation.View.cases.Fit.make({}) }), open: true, children: [] })]);
    yield* Navigation.link(document, 0, { bounds: BOUNDS, target: Navigation.Target.cases.External.make({ uri: new URL('https://example.com') }) });
    yield* OptionalContent.create(document, { name: 'Draft', visible: false });
    const catalog = document.getTrailer().get('Root');
    catalog.put('OpenAction', { S: 'JavaScript', JS: document.newString('app.alert(1)') });
    catalog.put('PieceInfo', { Studio: { LastModified: document.newString('D:20260101000000Z') } });
    document.findPage(0).put('Thumb', document.addStream(new Uint8Array([0]), { Width: 1, Height: 1, ColorSpace: 'DeviceGray', BitsPerComponent: 8 }));
    return yield* Document.save(document, Document.WriteOptions.cases.Incremental.make({}));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('hidden information', () => {
    it.effect(
        'counts what each category hides, hidden layers, and earlier revisions',
        Effect.fnUntraced(function* () {
            const report = yield* HiddenInformation.find(yield* Document.open(yield* laden));
            assert.deepStrictEqual(report, { found: FOUND, hiddenGroups: 1, revisions: 1 });
        }),
    );

    it.effect.each(HiddenInformation.Category.literals)(
        'removes %s and the earlier revisions, and nothing else',
        Effect.fnUntraced(function* (category) {
            const bytes = yield* HiddenInformation.remove(yield* Document.open(yield* laden), new Set([category]));
            yield* qpdf(bytes);
            const report = yield* HiddenInformation.find(yield* Document.open(bytes));
            assert.deepStrictEqual(report, { found: new Map(FOUND.entries().filter(([held]) => held !== category)), hiddenGroups: 1, revisions: 0 });
        }),
    );
});
