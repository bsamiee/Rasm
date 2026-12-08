import { closeSync, fstatSync, openSync, readSync } from 'node:fs';
import { systemError } from '@rasm/process/errno';
import { Effect, Function } from 'effect';
import { Document } from '#/document';

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = Effect.fn('DocumentFile.open')(function* (path: string, password?: string) {
    const failure = (method: string) => (cause: unknown) => systemError({ module: 'DocumentFile', method, pathOrDescriptor: path, cause });
    const descriptor = yield* Effect.acquireRelease(Effect.try({ try: () => openSync(path, 'r'), catch: failure('open') }), (opened) => Effect.sync(() => closeSync(opened)));
    const { size } = yield* Effect.try({ try: () => fstatSync(descriptor), catch: failure('fstat') });
    const stream = yield* Document.stream({ fileSize: () => size, read: (memory, offset, length, position) => readSync(descriptor, memory, offset, length, position), close: Function.constVoid });
    return yield* Document.open(stream, password);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DocumentFile = { open } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DocumentFile };
