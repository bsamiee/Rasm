import { constants } from 'node:fs';
import { basename, dirname, extname } from 'node:path';
import { ZipFile } from 'node:zlib';
import { Array, Cause, Effect, FileSystem, Formatter, Function, Option, Order, Predicate, Result, type Schema, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { NxError } from '#/errors';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const UTF8 = new TextDecoder('utf-8', { fatal: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = (subject: string) => (cause: unknown) => new Cause.UnknownError(cause, `${subject}: ${Error.isError(cause) ? cause.message : Formatter.format(cause)}`);
const open = (archive: string) => Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: fail(archive) }));

const read = Effect.fnUntraced(function* (archive: string, member: string) {
    const missing = () => new Cause.NoSuchElementError(`${member} in ${archive}`);
    const opened = Effect.gen(function* () {
        const zip = yield* open(archive);
        return yield* zip.has(member) ? Effect.tryPromise({ try: () => zip.get(member).then((entry) => entry.content()), catch: fail(`${member} in ${archive}`) }) : Effect.fail(missing());
    });
    const streamed = FileSystem.FileSystem.use((fs) =>
        fs.stream(archive).pipe(
            Stream.pipeThroughChannel(Zip.decode()),
            Stream.mapEffect(({ header, body }) => (header.type === 'File' && header.path === member ? Stream.mkUint8Array(body).pipe(Effect.asSome) : Stream.runDrain(body).pipe(Effect.as(Option.none<Uint8Array>())))),
            Stream.mapError(fail(archive)),
            Stream.filterMap((content) => Result.fromOption(content, Function.constVoid)),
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
}, Effect.scoped);

const encode = Effect.fnUntraced(function* <E, R>(destination: string, files: readonly Zip.Entry<E, R>[]) {
    const fs = yield* FileSystem.FileSystem;
    yield* Stream.fromIterable(Array.sortWith(files, ({ header }) => header.path, Order.String)).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.run(fs.sink(destination)));
});

const ZipArchive = {
    isFinished: (file: string) => extname(file) === '.zip' && !basename(file).startsWith('.'),
    read,
    decode: <S extends Schema.Top>(schema: S, archive: string, member: string, decoding: Parameters<typeof NxWorkspace.decode<S, string>>[2] = {}) =>
        read(archive, member).pipe(
            Effect.flatMap((bytes) => Effect.try({ try: () => UTF8.decode(bytes), catch: NxError.undecodable(`${archive}/${member}`) })),
            Effect.flatMap(NxWorkspace.decode<S, string>(schema, `${archive}/${member}`, decoding)),
        ),
    write: Effect.fnUntraced(function* (destination: string, entries: Iterable<readonly [name: string, source: string]>) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* Effect.forEach(entries, ([name, source]) => Effect.map(fs.stat(source), ({ type, mode }) => (type === 'File' ? [Zip.fileStream(name, fs.stream(source), { mode: mode & ~constants.S_IFMT })] : [])), { concurrency: 'unbounded' });
        yield* encode(destination, files.flat());
    }),
    normalize: Effect.fnUntraced(function* (archive: string) {
        const fs = yield* FileSystem.FileSystem;
        const temporary = yield* fs.makeTempFileScoped({ directory: dirname(archive) });
        const rewrite = Effect.gen(function* () {
            const zip = yield* open(archive);
            const members = yield* Effect.forEach(zip.keys(), (name) => Effect.tryPromise({ try: () => zip.get(name), catch: fail(`${name} in ${archive}`) }), { concurrency: 'unbounded' });
            const files = members.flatMap((member) => (member.isFile ? [Zip.fileStream(member.name, Stream.fromAsyncIterable(member.contentIterator(), fail(`${member.name} in ${archive}`)), { mode: member.mode === 0 ? undefined : member.mode })] : []));
            yield* encode(temporary, files);
        });
        yield* Effect.scoped(rewrite);
        yield* fs.rename(temporary, archive);
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ZipArchive };
