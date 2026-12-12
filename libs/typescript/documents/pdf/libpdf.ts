import type { PDF } from '@libpdf/core';
import { Effect } from 'effect';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const engine = Effect.tryPromise({ try: () => import('@libpdf/core'), catch: PdfError.from({ _tag: 'Unavailable' }, '@libpdf/core') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Libpdf = {
    engine,
    load: (bytes: Uint8Array, subject = 'document', password?: string): Effect.Effect<PDF, PdfError> =>
        engine.pipe(
            Effect.flatMap(({ PDF }) => Effect.tryPromise({ try: () => PDF.load(bytes, password === undefined ? {} : { credentials: password }), catch: PdfError.from({ _tag: 'Malformed' }, subject) })),
            Effect.filterOrFail(
                (document) => !document.isEncrypted || document.isAuthenticated,
                () => PdfError.of({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' }, subject),
            ),
        ),
    save: (document: PDF, subject = 'document write', options?: Parameters<PDF['save']>[0]): Effect.Effect<Uint8Array, PdfError> => Effect.tryPromise({ try: () => document.save(options), catch: PdfError.from({ _tag: 'Engine', engine: 'libpdf' }, subject) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Libpdf };
