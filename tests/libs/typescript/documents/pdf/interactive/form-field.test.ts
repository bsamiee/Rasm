import { assert, describe, it } from '@effect/vitest';
import { Raster } from '@rasm/pdf/content/raster';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import { PdfDocument } from '@rasm/pdf/document';
import { Annotation } from '@rasm/pdf/interactive/annotation';
import { FormField } from '@rasm/pdf/interactive/form-field';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option } from 'effect';
import { pageTexts } from '#/page-texts';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const values = (document: PdfDocument) =>
    FormField.list(document).pipe(
        Effect.map((fields) =>
            Object.fromEntries(
                fields.map((field) => [
                    field.name,
                    FormField.match(field, {
                        Text: ({ value }) => value,
                        Checkbox: ({ checked }) => checked,
                        Radio: ({ selected }) => Option.getOrUndefined(selected),
                        ComboBox: ({ selected }) => Option.getOrUndefined(selected),
                        ListBox: ({ selected }) => selected,
                        Signature: ({ signed }) => signed,
                        Button: () => undefined,
                    }),
                ]),
            ),
        ),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const FILLED = { code: 'A1B2C', agree: true, plan: 'basic', country: 'DE', tags: ['alpha', 'gamma'] };
const form = samplePdf({}).pipe(
    Effect.tap((document) => {
        const widgetAt = (row: number, { x = 50, width = 30 } = {}) => ({ page: 0, bounds: Box.make({ x, y: 50 + 40 * row, width, height: 18 }) });
        return FormField.create(document, [
            FormField.Definition.Text({ name: 'code', maxLength: 5, widgets: [widgetAt(0, { width: 80 })] }),
            FormField.Definition.Checkbox({ name: 'agree', widgets: [widgetAt(1)] }),
            FormField.Definition.Radio({
                name: 'plan',
                widgets: [
                    { ...widgetAt(2), option: 'basic' },
                    { ...widgetAt(2, { x: 90 }), option: 'pro' },
                ],
            }),
            FormField.Definition.ComboBox({ name: 'country', options: ['US', 'DE', 'JP'], widgets: [widgetAt(3)] }),
            FormField.Definition.ListBox({ name: 'tags', options: ['alpha', 'beta', 'gamma'], multiSelect: true, widgets: [widgetAt(4)] }),
            FormField.Definition.Signature({ name: 'approval' }),
        ]);
    }),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('form fields', () => {
    it.effect(
        'creates a field of every kind at its place on the page',
        Effect.fnUntraced(function* () {
            const document = yield* form;
            const read = yield* readWithQpdf(yield* document.bytes);
            const fields = yield* FormField.list(document);
            assert.deepStrictEqual(
                [0, 1, 2, 3, 4, 5].map((index) => [read('trailer', '/Root', '/AcroForm', '/Fields', index, '/T'), read('trailer', '/Root', '/AcroForm', '/Fields', index, '/FT')]),
                [
                    ['u:code', '/Tx'],
                    ['u:agree', '/Btn'],
                    ['u:plan', '/Btn'],
                    ['u:country', '/Ch'],
                    ['u:tags', '/Ch'],
                    ['u:approval', '/Sig'],
                ],
            );
            assert.deepStrictEqual(read('trailer', '/Root', '/AcroForm', '/Fields', 0, '/Kids', 0, '/Rect'), [50, 724, 130, 742]);
            assert.deepStrictEqual(fields[0]?.widgets, [{ page: 0, bounds: Box.make({ x: 50, y: 50, width: 80, height: 18 }) }]);
        }),
    );

    it.effect(
        'fills each kind of field with its own value',
        Effect.fnUntraced(function* () {
            const document = yield* form;
            yield* FormField.fill(document, FILLED);
            const bytes = yield* document.save();
            const read = yield* readWithQpdf(bytes);
            assert.deepStrictEqual(yield* Effect.flatMap(PdfDocument.open(bytes), values), FILLED);
            assert.deepStrictEqual(
                [0, 3, 4].map((index) => read('trailer', '/Root', '/AcroForm', '/Fields', index, '/V')),
                ['u:A1B2C', 'u:DE', ['u:alpha', 'u:gamma']],
            );
        }),
    );

    it.effect(
        'refuses to create a field while a transaction is open',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const { reason } = yield* Effect.flip(document.transact('Add', FormField.create(document, [FormField.Definition.Signature({ name: 'approval' })])));
            assert.deepStrictEqual([reason, (yield* readWithQpdf(document))('trailer', '/Root', '/AcroForm')], [{ _tag: 'Invalid' }, undefined]);
        }),
    );

    it.effect(
        'resets the named fields or the whole form',
        Effect.fnUntraced(function* () {
            const document = yield* form;
            const blank = yield* values(document);
            yield* FormField.fill(document, FILLED);
            yield* FormField.reset(document, ['code']);
            const afterNamedReset = yield* values(document);
            yield* FormField.reset(document);
            assert.deepStrictEqual([afterNamedReset, yield* values(document)], [{ ...FILLED, code: '' }, blank]);
        }),
    );

    it.effect(
        'flattens fields into the text a person filled in',
        Effect.fnUntraced(function* () {
            const document = yield* form;
            yield* FormField.fill(document, FILLED);
            yield* Annotation.flatten(document, { widgets: false });
            const alive = yield* FormField.list(document);
            yield* Annotation.flatten(document);
            yield* readWithQpdf(document);
            const [text = ''] = yield* pageTexts(document);
            assert.deepStrictEqual([alive.length, yield* FormField.list(document), ['A1B2C', 'US', 'DE', 'JP'].filter((value) => text.includes(value))], [5, [], ['A1B2C', 'DE']]);
        }),
    );

    it.effect(
        'shows which entries of a list are chosen once it is flattened, and brings the first of them into view',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* FormField.create(document, [FormField.Definition.ListBox({ name: 'trades', options: ['Steel', 'Glass', 'Timber', 'Stone', 'Brick'], multiSelect: true, widgets: [{ page: 0, bounds: Box.make({ x: 72, y: 72, width: 100, height: 45 }) }] })]);
            yield* FormField.fill(document, { trades: ['Timber', 'Brick'] });
            yield* Annotation.flatten(document);
            const page = yield* document.page(0);
            const { data, width } = yield* Raster.render(page, { resolution: 72 });
            const { words } = yield* TextLayout.of(page);
            assert.deepStrictEqual(
                words.map(({ text, quads: [quad] }) => [text, data.at((Math.round(quad.center.y) * width + 160) * 4) !== 255]),
                [
                    ['Timber', true],
                    ['Stone', false],
                    ['Brick', true],
                ],
            );
        }),
    );

    it.effect.each([
        { name: 'text longer than its field', entries: { code: 'TOO_LONG' }, expected: 'Invalid' },
        { name: 'a choice outside the options', entries: { country: 'FR' }, expected: 'Invalid' },
        { name: 'a radio option without a button', entries: { plan: 'enterprise' }, expected: 'Invalid' },
        { name: 'a word for a checkbox', entries: { agree: 'yes' }, expected: 'Invalid' },
        { name: 'a field the form lacks', entries: { ghost: 'value' }, expected: 'Missing' },
    ])(
        'refuses $name and writes no other entry',
        Effect.fnUntraced(function* ({ entries, expected }) {
            const document = yield* form;
            const blank = yield* values(document);
            const { reason } = yield* Effect.flip(FormField.fill(document, { tags: ['beta'], ...entries }));
            assert.deepStrictEqual([reason._tag, yield* values(document)], [expected, blank]);
        }),
    );

    it.effect(
        'refuses to reset a field the form lacks and to fill a signature',
        Effect.fnUntraced(function* () {
            const document = yield* form;
            yield* document.use('signature widget', (pdf) => {
                const signature = pdf.addObject({ Type: 'Annot', Subtype: 'Widget', FT: 'Sig', T: pdf.newString('seal'), Rect: [50, 50, 150, 90], P: pdf.findPage(0) });
                pdf.findPage(0).get('Annots').push(signature);
                pdf.getTrailer().get('Root', 'AcroForm', 'Fields').push(signature);
            });
            const before = yield* values(document);
            const refusals = yield* Effect.all([Effect.flip(FormField.reset(document, ['ghost'])), Effect.flip(FormField.fill(document, { seal: 'signed' }))]);
            assert.deepStrictEqual([before['seal'], refusals.map(({ reason }) => reason._tag), yield* values(document)], [false, ['Missing', 'Invalid'], before]);
        }),
    );
});
