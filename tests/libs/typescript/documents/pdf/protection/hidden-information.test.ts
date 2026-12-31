import { assert, describe, it } from '@effect/vitest';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { PdfDocument } from '@rasm/pdf/document';
import { HiddenInformation } from '@rasm/pdf/protection/hidden-information';
import { Array, Effect, Record } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

const TRACES: Record<typeof HiddenInformation.Category.Type, readonly (readonly string[])[]> = {
    Metadata: [['hidden-title'], ['hidden-packet']],
    Attachments: [['embedded-name', 'embedded-file'], ['associated-file'], ['pinned-label', 'pinned-file']],
    Scripts: [['named-script'], ['opened-program'], ['submitted-address'], ['launched-program']],
    Comments: [['note-text', 'popup-text']],
    FormFields: [['field-name', 'widget-look', 'form-template']],
    Bookmarks: [['chapter-title']],
    Links: [['link-address']],
    Thumbnails: [['thumbnail-image']],
    PrivateData: [['studio-data']],
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const traced = (bytes: Uint8Array) => {
    const text = new TextDecoder('latin1').decode(bytes);
    return Record.map(TRACES, (items) => items.map((traces) => traces.filter((trace) => text.includes(trace))).filter(Array.isReadonlyArrayNonEmpty));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const sampleWithEverything = Effect.gen(function* () {
    const document = yield* samplePdf({ lines: ['Shown'] });
    yield* OptionalContent.create(document, { name: 'Draft', visible: false });
    yield* document.use('hidden entries', (pdf) => {
        const page = pdf.findPage(0);
        const catalog = pdf.getTrailer().get('Root');
        const text = (value: string) => pdf.newString(value);
        const file = (name: string) => pdf.addObject({ Type: 'Filespec', F: text(name), EF: { F: pdf.addStream(name, { Type: 'EmbeddedFile' }) } });
        const annotation = (Subtype: string, entries: object) => pdf.addObject({ Type: 'Annot', Subtype, Rect: [10, 10, 50, 50], ...entries });
        const note = annotation('Text', { Contents: text('note-text') });
        const popup = annotation('Popup', { Parent: note, Contents: text('popup-text') });
        note.put('Popup', popup);
        const field = pdf.addObject({ FT: 'Tx', T: text('field-name') });
        const widget = annotation('Widget', { Parent: field, DA: text('widget-look') });
        field.put('Kids', [widget]);
        const outlines = pdf.addObject({ Type: 'Outlines' });
        const chapter = pdf.addObject({ Title: text('chapter-title'), Parent: outlines });
        outlines.put('First', chapter);
        outlines.put('Last', chapter);
        pdf.getTrailer().get('Info').put('Title', text('hidden-title'));
        Record.toEntries({
            Metadata: pdf.addStream('hidden-packet', { Type: 'Metadata', Subtype: 'XML' }),
            Names: { EmbeddedFiles: { Names: [text('embedded-name'), file('embedded-file')] }, JavaScript: { Names: [text('a'), pdf.addObject({ S: 'JavaScript', JS: text('named-script') })] } },
            AF: [file('associated-file')],
            OpenAction: { S: 'Launch', F: text('opened-program') },
            AA: { WC: { S: 'SubmitForm', F: text('submitted-address') } },
            AcroForm: { Fields: [field], XFA: pdf.addStream('form-template', {}) },
            Outlines: outlines,
        }).forEach(([key, value]) => {
            catalog.put(key, value);
        });
        page.put('PieceInfo', { Studio: { Private: text('studio-data') } });
        page.put('Thumb', pdf.addStream('thumbnail-image', { Width: 1, Height: 1 }));
        page.put('Annots', [note, popup, widget, annotation('FileAttachment', { Contents: text('pinned-label'), FS: file('pinned-file') }), annotation('Link', { A: { S: 'URI', URI: text('link-address') } }), annotation('Screen', { A: { S: 'Launch', F: text('launched-program') } })]);
    });
    return yield* Effect.flatMap(document.bytes, (bytes) => PdfDocument.open(bytes));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('hidden information', () => {
    it.effect(
        'counts each thing a category hides once, with hidden layers and earlier revisions',
        Effect.fnUntraced(function* () {
            const { counts, hiddenGroupCount, earlierRevisions } = yield* HiddenInformation.find(yield* sampleWithEverything);
            assert.deepStrictEqual([Record.fromEntries(counts), hiddenGroupCount, earlierRevisions], [Record.map(TRACES, ({ length }) => length), 1, 1]);
        }),
    );

    it.effect.each(HiddenInformation.Category.literals)(
        'leaves no trace of %s in the file, keeps every other category, and drops the earlier revisions',
        Effect.fnUntraced(function* (category) {
            const document = yield* sampleWithEverything;
            const bytes = yield* HiddenInformation.remove(document, new Set([category]), { streams: 'decompressed' });
            yield* readWithQpdf(bytes);
            const { earlierRevisions } = yield* Effect.flatMap(PdfDocument.open(bytes), HiddenInformation.find);
            assert.deepStrictEqual([traced(bytes), earlierRevisions], [{ ...TRACES, [category]: [] }, 0]);
        }),
    );
});
