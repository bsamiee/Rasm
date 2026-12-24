import { constants } from 'node:fs';
import { basename, extname } from 'node:path';
import { ZipFile } from 'node:zlib';
import { Array, Cause, Effect, FileSystem, Formatter, Function, Option, Order, Predicate, Result, Stream } from 'effect';
import { Zip } from 'effect/encoding';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ZipArchive = {
    isFinished: (file: string) => extname(file) === '.zip' && !basename(file).startsWith('.'),
    read: Effect.fnUntraced(function* (archive: string, member: string) {
        const fail = (subject: string) => (cause: unknown) => new Cause.UnknownError(cause, `${subject}: ${Error.isError(cause) ? cause.message : Formatter.format(cause)}`);
        const missing = () => new Cause.NoSuchElementError(`${member} in ${archive}`);
        const opened = Effect.gen(function* () {
            const zip = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: fail(archive) }));
            return yield* zip.has(member) ? Effect.tryPromise({ try: () => zip.get(member).then((entry) => entry.content()), catch: fail(`${member} in ${archive}`) }) : Effect.fail(missing());
        });
        const streamed = FileSystem.FileSystem.use((fs) =>
            fs.stream(archive).pipe(
                Stream.pipeThroughChannel(Zip.decode()),
                Stream.mapEffect(({ header, body }) => (header.type === 'File' && header.path === member ? Stream.mkUint8Array(body).pipe(Effect.asSome) : Stream.runDrain(body).pipe(Effect.as(Option.none<Uint8Array>())))),
                Stream.mapError(fail(archive)),
                Stream.filterMap((found) => Result.fromOption(found, Function.constVoid)),
                Stream.runHead,
                Effect.flatMap(Effect.fromOption(missing)),
            ),
        );
        return yield* opened.pipe(
            Effect.catchIf(
                (error) => error._tag === 'UnknownError' && Predicate.hasProperty(error.cause, 'code') && error.cause.code === 'ERR_ZIP_INVALID_ARCHIVE',
                () => streamed,
            ),
        );
    }, Effect.scoped),
    write: Effect.fnUntraced(function* (destination: string, entries: Iterable<readonly [name: string, source: string]>) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* Effect.forEach(entries, ([name, source]) => Effect.map(fs.stat(source), ({ type, mode }) => (type === 'File' ? [Zip.fileStream(name, fs.stream(source), { mode: mode & ~constants.S_IFMT })] : [])), { concurrency: 'unbounded' });
        yield* Stream.fromIterable(Array.sortWith(files.flat(), ({ header }) => header.path, Order.String)).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.run(fs.sink(destination)));
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ZipArchive };
