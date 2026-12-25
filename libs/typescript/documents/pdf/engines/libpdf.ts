import type { PDF } from '@libpdf/core';
import { Effect } from 'effect';
import type { PdfDocument } from '#/document';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const library = Effect.tryPromise({ try: () => import('@libpdf/core'), catch: PdfError.from({ _tag: 'Unavailable' }, '@libpdf/core') });

const Libpdf = {
    library,
    load: Effect.fnUntraced(function* (document: PdfDocument) {
        const bytes = yield* document.bytes;
        const { PDF: Reader } = yield* library;
        return yield* Effect.tryPromise({ try: () => Reader.load(bytes, document.password === undefined ? {} : { credentials: document.password }), catch: PdfError.from({ _tag: 'Malformed' }, 'document') });
    }),
    save: (document: PDF, options?: Parameters<PDF['save']>[0]) => Effect.tryPromise({ try: () => document.save(options), catch: PdfError.from({ _tag: 'Failed', engine: 'libpdf' }, 'document write') }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Libpdf };
