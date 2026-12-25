import { TextLayout } from '@rasm/pdf/content/text-layout';
import type { Document } from '@rasm/pdf/document';
import { Effect, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pageTexts = (document: Document) => Stream.runCollect(document.pages((page) => Effect.map(TextLayout.of(page), ({ text }) => text.trim())));

// --- [EXPORTS] -------------------------------------------------------------------------

export { pageTexts };
