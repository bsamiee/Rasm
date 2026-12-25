import { PdfReader } from '@rasm/web-media/view/pdf/reader';
import { Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Component } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { lockedPdf, samplePdf } from '#/sample-pdf.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheet = Html.component({ name: 'Sheet', props: Schema.Struct({ url: Schema.String, mode: Schema.optional(PdfReader.Mode) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => PdfReader(h, { props: { source: { url: h.props.url }, page: 1, mode: h.props.mode ?? PdfReader.Mode.cases.Full.make({}) }, onEmit: () => undefined }),
});

const url = samplePdf({ pages: ['Wall section', 'Drywall and wallpaper', 'WALL schedule'], prefix: 'A-' });

const locked = await lockedPdf('harbour', { pages: ['Sealed sheet'] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfReaderCases = Case.make(Component.provide(Sheet, AtomRegistry.layer), {
    open: { props: { url } },
    preview: { props: { url, mode: PdfReader.Mode.cases.Preview.make({}) } },
    scripts: { props: { url: samplePdf({ pages: ['dcba', '12'], letters: { a: 'ك', b: 'ت', c: 'ا', d: 'ب', 1: '١', 2: '٢' } }) } },
    locked: { props: { url: locked } },
    missing: { props: { url: '/no-such-file.pdf' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfReaderCases };
