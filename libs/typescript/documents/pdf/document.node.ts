import { closeSync, fstatSync, openSync, readSync } from 'node:fs';
import { Effect, Function, Option, PlatformError, Schema, Struct } from 'effect';
import { Document } from '#/document';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ERRNO = {
    ENOENT: 'NotFound',
    EACCES: 'PermissionDenied',
    EPERM: 'PermissionDenied',
    EISDIR: 'BadResource',
    ENOTDIR: 'BadResource',
    ELOOP: 'BadResource',
    ENAMETOOLONG: 'BadResource',
    EBUSY: 'Busy',
} as const satisfies Record<string, PlatformError.SystemErrorTag>;

// --- [MODELS] --------------------------------------------------------------------------

const Errno = Schema.Struct({ code: Schema.Literals(Struct.keys(ERRNO)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const failure = (method: string, path: string) => (cause: unknown) =>
    PlatformError.systemError({
        _tag: Schema.decodeUnknownOption(Errno)(cause).pipe(
            Option.map(({ code }) => ERRNO[code]),
            Option.getOrElse((): PlatformError.SystemErrorTag => 'Unknown'),
        ),
        module: 'DocumentFile',
        method,
        pathOrDescriptor: path,
        cause,
    });

const open = Effect.fn('DocumentFile.open')(function* (path: string, password?: string) {
    const descriptor = yield* Effect.acquireRelease(Effect.try({ try: () => openSync(path, 'r'), catch: failure('open', path) }), (opened) => Effect.sync(() => closeSync(opened)));
    const { size } = yield* Effect.try({ try: () => fstatSync(descriptor), catch: failure('fstat', path) });
    const stream = yield* Document.stream({ fileSize: () => size, read: (memory, offset, length, position) => readSync(descriptor, memory, offset, length, position), close: Function.constVoid });
    return yield* Document.open(stream, password);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DocumentFile = { open } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DocumentFile };
