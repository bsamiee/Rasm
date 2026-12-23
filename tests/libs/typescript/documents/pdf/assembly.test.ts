import { assert, describe, it } from '@effect/vitest';
import { Assembly } from '@rasm/pdf/assembly';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Navigation } from '@rasm/pdf/interactive/navigation';
import { Attachments } from '@rasm/pdf/interchange/attachments';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Box } from '@rasm/vector/primitives/box';
import { Effect } from 'effect';
import type { PDFObject } from 'mupdf';
import { MIMEType } from 'whatwg-mimetype';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = (bytes: Uint8Array) =>
    Document.open(bytes).pipe(
        Effect.flatMap((document) => Effect.forEach(Document.indices(document), (index) => Text.extract({ document, index }))),
        Effect.map((layouts) => layouts.map((layout) => layout.text().trim())),
        Effect.scoped,
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const layered = Effect.fnUntraced(function* (name: string, configure: (shown: PDFObject, hidden: PDFObject) => object) {
    const document = yield* Document.open(yield* samplePdf({ lines: [name] }));
    const shown = document.addObject({ Type: 'OCG', Name: document.newString(`${name} shown`) });
    const hidden = document.addObject({ Type: 'OCG', Name: document.newString(`${name} hidden`) });
    document
        .getTrailer()
        .get('Root')
        .put('OCProperties', { OCGs: [shown, hidden], ...configure(shown, hidden) });
    return yield* Document.save(document);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('PDF assembly', () => {
    it.effect(
        'keeps each source layer state when merged sources disagree on the base state',
        Effect.fnUntraced(function* () {
            const merged = yield* Assembly.merge([{ bytes: yield* layered('Alpha', (shown, hidden) => ({ D: { BaseState: 'OFF', ON: [shown] }, Configs: [{ BaseState: 'OFF', ON: [hidden] }] })) }, { bytes: yield* layered('Beta', (_shown, hidden) => ({ D: { BaseState: 'ON', OFF: [hidden] } })) }]);
            const groups = yield* OptionalContent.groups(yield* Document.open(merged));
            const alternate = ['trailer', '/Root', '/OCProperties', '/Configs', 0] as const;
            const read = yield* qpdf(merged);
            assert.deepStrictEqual(
                groups.map(({ name, visible }) => ({ name, visible })),
                [
                    { name: 'Alpha shown', visible: true },
                    { name: 'Alpha hidden', visible: false },
                    { name: 'Beta shown', visible: true },
                    { name: 'Beta hidden', visible: false },
                ],
            );
            assert.deepStrictEqual([read(...alternate, '/BaseState'), ...[0, 1].flatMap((index) => ['/ON', '/OFF'].map((state) => read(...alternate, state, index, '/Name')))], ['/Unchanged', 'u:Alpha hidden', 'u:Alpha shown', undefined, undefined]);
        }),
    );

    it.effect(
        'carries the transparency group of a merged page',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            document.findPage(0).put('Group', document.addObject({ Type: 'Group', S: 'Transparency', CS: 'DeviceRGB', I: true }));
            const merged = yield* Assembly.merge([{ bytes: yield* samplePdf({}) }, { bytes: yield* Document.save(document) }]);
            assert.deepStrictEqual((yield* qpdf(merged))('pages', 1, 'object', '/Group'), { '/Type': '/Group', '/S': '/Transparency', '/CS': '/DeviceRGB', '/I': true });
        }),
    );

    it.effect(
        'merges the chosen pages of an encrypted source in their given order',
        Effect.fnUntraced(function* () {
            const bytes = yield* Encryption.protect(yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] }, { lines: ['Third'] }), { userPassword: 'user', ownerPassword: 'owner' });
            const merged = yield* Assembly.merge([{ bytes, password: 'user', pages: [2, 0] }, { bytes: yield* samplePdf({ lines: ['Fourth'] }) }]);
            yield* qpdf(merged);
            assert.deepStrictEqual(yield* texts(merged), ['Third', 'First', 'Fourth']);
        }),
    );

    it.effect(
        'splits pages into one file per group',
        Effect.fnUntraced(function* () {
            const parts = yield* Assembly.split({ bytes: yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] }, { lines: ['Third'] }) }, [[2, 0], [1]]);
            assert.deepStrictEqual(yield* Effect.forEach(parts, texts), [['Third', 'First'], ['Second']]);
        }),
    );

    it.effect(
        'repeats a page without the entries one page alone may own',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] }));
            document.findPage(0).put('Annots', [document.addObject({ Type: 'Annot', Subtype: 'Text', Rect: [10, 10, 30, 30] })]);
            document.findPage(0).put('StructParents', 7);
            yield* Assembly.arrange(document, [1, 0, 0]);
            const arranged = yield* Document.save(document);
            const read = yield* qpdf(arranged);
            assert.deepStrictEqual(yield* texts(arranged), ['Second', 'First', 'First']);
            assert.deepStrictEqual(
                [0, 1, 2].map((page) => [read('pages', page, 'object', '/Annots', 0, '/Subtype'), read('pages', page, 'object', '/StructParents')]),
                [
                    [undefined, undefined],
                    ['/Text', 7],
                    [undefined, undefined],
                ],
            );
        }),
    );

    it.effect(
        'keeps the outline and attachments of a rearranged document',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}, {}));
            yield* Navigation.setOutline(document, [{ title: 'Start', open: true, children: [] }]);
            yield* Attachments.add(document, { name: 'data.csv', media: new MIMEType('text/csv'), bytes: new Uint8Array([1]) });
            yield* Assembly.arrange(document, [1, 0]);
            const read = yield* qpdf(yield* Document.save(document));
            assert.deepStrictEqual([read('outlines', 0, 'title'), read('attachments', 'data.csv', 'preferredname')], ['Start', 'data.csv']);
        }),
    );

    it.effect(
        'turns a page from its inherited rotation within one full circle',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            document.getTrailer().get('Root', 'Pages').put('Rotate', 180);
            yield* Assembly.rotate(document, [0], 270);
            assert.strictEqual((yield* qpdf(yield* Document.save(document)))('pages', 0, 'object', '/Rotate'), 90);
        }),
    );

    it.effect(
        'writes page boxes given from the top left corner in PDF user space',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ width: 612, height: 792 }));
            yield* Assembly.setBoundaries(document, [0], { CropBox: Box.make({ x: 18, y: 20, width: 570, height: 700 }), TrimBox: Box.make({ x: 36, y: 40, width: 520, height: 650 }) });
            const read = yield* qpdf(yield* Document.save(document));
            assert.deepStrictEqual(
                ['/MediaBox', '/CropBox', '/TrimBox', '/BleedBox'].map((box) => read('pages', 0, 'object', box)),
                [[0, 0, 612, 792], [18, 72, 588, 772], [36, 102, 556, 752], undefined],
            );
        }),
    );

    it.effect(
        'refuses page indices outside the document in every operation',
        Effect.fnUntraced(function* () {
            const bytes = yield* samplePdf({});
            const document = yield* Document.open(bytes);
            document.findPage(0).put('Rotate', 180);
            const refusals = yield* Effect.all([Effect.flip(Assembly.merge([{ bytes, pages: [1] }])), Effect.flip(Assembly.split({ bytes }, [[0, 1]])), Effect.flip(Assembly.arrange(document, [1])), Effect.flip(Assembly.rotate(document, [0, 1], 90)), Effect.flip(Assembly.setBoundaries(document, [1], {}))]);
            assert.deepStrictEqual(
                refusals.map(({ _tag }) => _tag),
                ['NoSuchElementError', 'NoSuchElementError', 'NoSuchElementError', 'NoSuchElementError', 'NoSuchElementError'],
            );
            assert.strictEqual((yield* qpdf(yield* Document.save(document)))('pages', 0, 'object', '/Rotate'), 180);
        }),
    );
});
