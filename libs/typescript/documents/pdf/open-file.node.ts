import { closeSync, fstatSync, openSync, readSync } from 'node:fs';
import { Effect, Predicate } from 'effect';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFile = Effect.fn('openFile')(function* (path: string, options?: Parameters<typeof PdfDocument.open>[1]) {
    const failure = (cause: unknown) => PdfError.of({ _tag: Predicate.hasProperty(cause, 'code') && (cause.code === 'ENOENT' || cause.code === 'ENOTDIR') ? 'Missing' : 'Unavailable' }, path, cause);
    const descriptor = yield* Effect.acquireRelease(Effect.try({ try: () => openSync(path, 'r'), catch: failure }), (opened) => Effect.sync(() => closeSync(opened)));
    const stats = yield* Effect.try({ try: () => fstatSync(descriptor), catch: failure });
    yield* stats.isFile() ? Effect.void : PdfError.of({ _tag: 'Unavailable' }, path);
    const { size } = stats;
    return yield* PdfDocument.open({ size, read: (memory, offset, length, position) => readSync(descriptor, memory, offset, length, position) }, options);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openFile };
