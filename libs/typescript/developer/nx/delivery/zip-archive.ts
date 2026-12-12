import { constants } from 'node:fs';
import { basename, extname } from 'node:path';
import { Array, Cause, Effect, FileSystem, Order, Stream } from 'effect';
import { Zip } from 'effect/encoding';

// --- [COMPOSITION] ---------------------------------------------------------------------

const ZipArchive = {
    isFinished: (file: string) => extname(file) === '.zip' && !basename(file).startsWith('.'),
    read: Effect.fnUntraced(function* (archive: string, member: string) {
        const fs = yield* FileSystem.FileSystem;
        const found = yield* fs.stream(archive).pipe(
            Stream.pipeThroughChannel(Zip.decode()),
            Stream.filter(({ header }) => header.path === member),
            Stream.mapEffect(({ body }) => Stream.mkUint8Array(body)),
            Stream.runHead,
        );
        return yield* Effect.fromOption(found, () => new Cause.NoSuchElementError(`${member} in ${archive}`));
    }),
    write: Effect.fnUntraced(function* (destination: string, entries: Iterable<readonly [name: string, source: string]>) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* Effect.forEach(entries, ([name, source]) => Effect.map(fs.stat(source), ({ type, mode }) => (type === 'File' ? [Zip.fileStream(name, fs.stream(source), { mode: mode & ~constants.S_IFMT })] : [])), { concurrency: 'unbounded' });
        yield* Stream.fromIterable(Array.sortWith(files.flat(), ({ header }) => header.path, Order.String)).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.run(fs.sink(destination)));
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ZipArchive };
