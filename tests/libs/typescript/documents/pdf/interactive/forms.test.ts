import { assert, describe, it } from '@effect/vitest';
import { Document } from '@rasm/pdf/document';
import { Forms } from '@rasm/pdf/interactive/forms';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option } from 'effect';
import type { PDFDocument } from 'mupdf';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILLED = { code: 'A1B2C', agree: true, plan: 'pro', country: 'DE', tags: ['alpha', 'gamma'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const form = samplePdf({}).pipe(
    Effect.flatMap((bytes) => {
        const at = (row: number, x = 50) => ({ page: 0, bounds: Box.make({ x, y: 50 + 40 * row, width: 30, height: 18 }) });
        return Forms.create(bytes, [
            Forms.FieldSpec.Text({ name: 'code', maxLength: 5, widgets: [at(0)] }),
            Forms.FieldSpec.Checkbox({ name: 'agree', widgets: [at(1)] }),
            Forms.FieldSpec.Radio({
                name: 'plan',
                widgets: [
                    { ...at(2), option: 'basic' },
                    { ...at(2, 90), option: 'pro' },
                ],
            }),
            Forms.FieldSpec.ComboBox({ name: 'country', options: ['US', 'DE', 'JP'], widgets: [at(3)] }),
            Forms.FieldSpec.ListBox({ name: 'tags', options: ['alpha', 'beta', 'gamma'], multiSelect: true, widgets: [at(4)] }),
            Forms.FieldSpec.Signature({ name: 'approval' }),
        ]);
    }),
);

const values = (document: PDFDocument) =>
    Forms.fields(document).pipe(
        Effect.map((fields) =>
            Object.fromEntries(
                fields.map((field) => [
                    field.name,
                    Forms.Field.match(field, {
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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('form fields', () => {
    it.effect(
        'creates a field of every kind at its place on the page',
        Effect.fnUntraced(function* () {
            const bytes = yield* form;
            const read = yield* qpdf(bytes);
            const fields = yield* Document.open(bytes).pipe(Effect.flatMap((document) => Forms.fields(document)));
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
            assert.deepStrictEqual(read('trailer', '/Root', '/AcroForm', '/Fields', 0, '/Kids', 0, '/Rect'), [50, 724, 80, 742]);
            assert.deepStrictEqual(fields[0]?.widgets, [{ page: 0, bounds: Box.make({ x: 50, y: 50, width: 30, height: 18 }) }]);
        }),
    );

    it.effect(
        'fills each kind of field with its own value',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* form);
            yield* Forms.fill(document, FILLED);
            const bytes = yield* Document.save(document);
            const read = yield* qpdf(bytes);
            assert.deepStrictEqual(yield* Document.open(bytes).pipe(Effect.flatMap((filled) => values(filled))), FILLED);
            assert.deepStrictEqual(
                [0, 3, 4].map((index) => read('trailer', '/Root', '/AcroForm', '/Fields', index, '/V')),
                ['u:A1B2C', 'u:DE', ['u:alpha', 'u:gamma']],
            );
        }),
    );

    it.effect(
        'resets the named fields or the whole form',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* form);
            const blank = yield* values(document);
            yield* Forms.fill(document, FILLED);
            yield* Forms.reset(document, ['code']);
            const named = yield* values(document);
            yield* Forms.reset(document);
            assert.deepStrictEqual([named, yield* values(document)], [{ ...FILLED, code: '' }, blank]);
        }),
    );

    it.effect(
        'flattens fields out of the document',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* form);
            yield* Forms.flatten(document);
            yield* qpdf(yield* Document.save(document));
            assert.deepStrictEqual(yield* Forms.fields(document), []);
        }),
    );

    it.effect.each([
        { name: 'text longer than its field', entries: { code: 'TOO_LONG' }, expected: 'SchemaError' },
        { name: 'a choice outside the options', entries: { country: 'FR' }, expected: 'SchemaError' },
        { name: 'a radio option without a button', entries: { plan: 'enterprise' }, expected: 'SchemaError' },
        { name: 'a word for a checkbox', entries: { agree: 'yes' }, expected: 'SchemaError' },
        { name: 'a field the form lacks', entries: { ghost: 'value' }, expected: 'NoSuchElementError' },
    ])(
        'refuses $name and writes no other entry',
        Effect.fnUntraced(function* ({ entries, expected }) {
            const document = yield* Document.open(yield* form);
            const blank = yield* values(document);
            const { _tag } = yield* Forms.fill(document, { tags: ['beta'], ...entries }).pipe(Effect.flip);
            assert.deepStrictEqual([_tag, yield* values(document)], [expected, blank]);
        }),
    );

    it.effect(
        'refuses to reset a field the form lacks',
        Effect.fnUntraced(function* () {
            const { _tag } = yield* Forms.reset(yield* Document.open(yield* form), ['ghost']).pipe(Effect.flip);
            assert.strictEqual(_tag, 'NoSuchElementError');
        }),
    );

    it.effect(
        'refuses to fill a signature',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const signature = document.addObject({ Type: 'Annot', Subtype: 'Widget', FT: 'Sig', T: document.newString('approval'), Rect: [50, 50, 150, 90], P: document.findPage(0) });
            document.findPage(0).put('Annots', [signature]);
            document
                .getTrailer()
                .get('Root')
                .put('AcroForm', { Fields: [signature] });
            assert.deepStrictEqual(yield* values(document), { approval: false });
            const { _tag } = yield* Forms.fill(document, { approval: 'signed' }).pipe(Effect.flip);
            assert.strictEqual(_tag, 'SchemaError');
        }),
    );
});
