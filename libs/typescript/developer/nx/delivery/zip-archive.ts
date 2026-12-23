import { constants } from 'node:fs';
import { basename, extname } from 'node:path';
import { ZipFile } from 'node:zlib';
import { Array, Cause, Effect, FileSystem, Formatter, Order, Stream } from 'effect';
import { Zip } from 'effect/encoding';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ZipArchive = {
    isFinished: (file: string) => extname(file) === '.zip' && !basename(file).startsWith('.'),
    read: Effect.fnUntraced(function* (archive: string, member: string) {
        const fail = (subject: string) => (cause: unknown) => new Cause.UnknownError(cause, `${subject}: ${Error.isError(cause) ? cause.message : Formatter.format(cause)}`);
        const zip = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: fail(archive) }));
        return yield* zip.has(member) ? Effect.tryPromise({ try: () => zip.get(member).then((entry) => entry.content()), catch: fail(`${member} in ${archive}`) }) : Effect.fail(new Cause.NoSuchElementError(`${member} in ${archive}`));
    }, Effect.scoped),
    write: Effect.fnUntraced(function* (destination: string, entries: Iterable<readonly [name: string, source: string]>) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* Effect.forEach(entries, ([name, source]) => Effect.map(fs.stat(source), ({ type, mode }) => (type === 'File' ? [Zip.fileStream(name, fs.stream(source), { mode: mode & ~constants.S_IFMT })] : [])), { concurrency: 'unbounded' });
        yield* Stream.fromIterable(Array.sortWith(files.flat(), ({ header }) => header.path, Order.String)).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.run(fs.sink(destination)));
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ZipArchive };
