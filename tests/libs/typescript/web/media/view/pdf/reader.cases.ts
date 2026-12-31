import { PdfReader } from '@rasm/web-media/view/pdf/reader';
import { Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Component, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { samplePdf } from '#/sample-pdf.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const SheetMessage = UiSchema.TaggedEnum({ Expanded: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheet = Html.component({ name: 'Sheet', props: Schema.Struct({ url: Schema.String, mode: Schema.optional(PdfReader.Mode) }), model: Schema.Struct({ mode: PdfReader.Mode }), message: SheetMessage }).make({
    init: ({ props: { mode = PdfReader.Mode.cases.Full.make({}) } }) => ({ mode }),
    update: { Expanded: ($) => $.evolve({ mode: PdfReader.Mode.cases.Full.make({}) }) },
    view: (h, { mode }) => PdfReader(h, { props: { source: { url: h.props.url }, page: 1, mode }, onEmit: () => undefined }),
});

const url = await samplePdf({ pages: ['Wall section', 'Drywall and wallpaper', 'WALL schedule'], prefix: 'A-' });

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfReaderCases = Case.make(Component.provide(Sheet, AtomRegistry.layer), {
    open: { props: { url } },
    preview: { props: { url, mode: PdfReader.Mode.cases.Preview.make({}) } },
    scripts: { props: { url: await samplePdf({ pages: ['dcba', '12'], letters: { a: 'ك', b: 'ت', c: 'ا', d: 'ب', 1: '١', 2: '٢' } }) } },
    repeated: { props: { url: await samplePdf({ pages: ['Cover sheet', 'Inside cover', 'Back cover'], prefix: 'Cover', numbered: false }) } },
    locked: { props: { url: await samplePdf({ pages: ['Sealed sheet'], password: 'harbour' }) } },
    missing: { props: { url: '/no-such-file.pdf' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfReaderCases };
