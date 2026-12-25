import { closeSync, fstatSync, openSync, readSync, statSync } from 'node:fs';
import { Effect, Predicate } from 'effect';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFile = Effect.fn('openFile')(function* (path: string, options?: Parameters<typeof PdfDocument.open>[1]) {
    const unavailable = PdfError.from({ _tag: 'Unavailable' }, path);
    const stats = yield* Effect.try({ try: () => statSync(path, { throwIfNoEntry: false }), catch: unavailable }).pipe(Effect.filterOrFail(Predicate.isNotUndefined, () => PdfError.of({ _tag: 'Missing' }, path)));
    yield* stats.isFile() ? Effect.void : unavailable();
    const descriptor = yield* Effect.acquireRelease(Effect.try({ try: () => openSync(path, 'r'), catch: unavailable }), (opened) => Effect.sync(() => closeSync(opened)));
    const { size } = yield* Effect.try({ try: () => fstatSync(descriptor), catch: unavailable });
    return yield* PdfDocument.open({ size, read: (memory, offset, length, position) => readSync(descriptor, memory, offset, length, position) }, options);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openFile };
