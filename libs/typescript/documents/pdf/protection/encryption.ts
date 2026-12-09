import type { ProtectionOptions, RemoveProtectionOptions } from '@libpdf/core';
import { Effect } from 'effect';
import { PdfError } from '#/errors';
import { Libpdf } from '#/libpdf';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Encryption = {
    protect: Effect.fn('Encryption.protect')(function* (bytes: Uint8Array, protection: ProtectionOptions, password?: string) {
        const document = yield* Libpdf.load(bytes, 'document', password);
        yield* Effect.try({ try: () => document.setProtection(protection), catch: PdfError.from({ _tag: 'Engine', engine: 'libpdf' }, 'document protection') });
        return yield* Libpdf.save(document);
    }),
    unprotect: Effect.fn('Encryption.unprotect')(function* (bytes: Uint8Array, password: string, options?: RemoveProtectionOptions) {
        const [{ PermissionDeniedError }, document] = yield* Effect.all([Libpdf.engine, Libpdf.load(bytes, 'document', password)]);
        yield* Effect.try({
            try: () => document.removeProtection(options),
            catch: (cause) => PdfError.of(cause instanceof PermissionDeniedError ? { _tag: 'PasswordRequired' } : { _tag: 'Engine', engine: 'libpdf' }, 'owner password', cause),
        });
        return yield* Libpdf.save(document);
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Encryption };
