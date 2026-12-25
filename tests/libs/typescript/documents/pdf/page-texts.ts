import { TextLayout } from '@rasm/pdf/content/text-layout';
import type { PdfDocument } from '@rasm/pdf/document';
import { Effect, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pageTexts = (document: PdfDocument) => Stream.runCollect(document.pages((page) => Effect.map(TextLayout.of(page), ({ text }) => text.trim())));

// --- [EXPORTS] -------------------------------------------------------------------------

export { pageTexts };
