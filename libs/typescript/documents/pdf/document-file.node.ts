import { closeSync, fstatSync, openSync, readSync } from 'node:fs';
import { Effect, Function, Predicate } from 'effect';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = Effect.fn('DocumentFile.open')(function* (path: string, password?: string) {
    const failure = (cause: unknown) => PdfError.of(Predicate.hasProperty(cause, 'code') && (cause.code === 'ENOENT' || cause.code === 'ENOTDIR') ? { _tag: 'Missing' } : { _tag: 'Unavailable' }, path, cause);
    const descriptor = yield* Effect.acquireRelease(Effect.try({ try: () => openSync(path, 'r'), catch: failure }), (opened) => Effect.sync(() => closeSync(opened)));
    const { size } = yield* Effect.try({ try: () => fstatSync(descriptor), catch: failure });
    const stream = yield* Document.stream({ fileSize: () => size, read: (memory, offset, length, position) => readSync(descriptor, memory, offset, length, position), close: Function.constVoid });
    return yield* Document.open(stream, password);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DocumentFile = { open } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DocumentFile };
