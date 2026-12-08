import type { PDF, ProtectionOptions, RemoveProtectionOptions } from '@libpdf/core';
import { Effect } from 'effect';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const libpdf = Effect.tryPromise({ try: () => import('@libpdf/core'), catch: PdfError.of({ _tag: 'Unavailable' }, '@libpdf/core') });

const load = (bytes: Uint8Array, password?: string): Effect.Effect<PDF, PdfError> =>
    libpdf.pipe(
        Effect.flatMap((engine) => Effect.tryPromise({ try: () => engine.PDF.load(bytes, password === undefined ? {} : { credentials: password }), catch: PdfError.of({ _tag: 'Malformed' }, 'document') })),
        Effect.filterOrFail(
            (document) => !document.isEncrypted || document.isAuthenticated,
            () => PdfError.of({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' }, 'document')(),
        ),
    );

const write = (document: PDF): Effect.Effect<Uint8Array, PdfError> => Effect.tryPromise({ try: () => document.save(), catch: PdfError.of({ _tag: 'Engine', engine: 'libpdf' }, 'document write') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Encryption = {
    protect: Effect.fn('Encryption.protect')(function* (bytes: Uint8Array, protection: ProtectionOptions, password?: string) {
        const document = yield* load(bytes, password);
        yield* Effect.try({ try: () => document.setProtection(protection), catch: PdfError.of({ _tag: 'Engine', engine: 'libpdf' }, 'document protection') });
        return yield* write(document);
    }),
    unprotect: Effect.fn('Encryption.unprotect')(function* (bytes: Uint8Array, password: string, options?: RemoveProtectionOptions) {
        const { PermissionDeniedError } = yield* libpdf;
        const document = yield* load(bytes, password);
        yield* Effect.try({
            try: () => document.removeProtection(options),
            catch: (cause) => PdfError.of(cause instanceof PermissionDeniedError ? { _tag: 'PasswordRequired' } : { _tag: 'Engine', engine: 'libpdf' }, 'owner password')(cause),
        });
        return yield* write(document);
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Encryption };
