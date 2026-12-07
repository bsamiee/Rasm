import { arrayBuffer } from 'node:stream/consumers';
import { parentPort, workerData } from 'node:worker_threads';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { Effect, Schema } from 'effect';
import { BuildError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class ArchiveRequest extends Schema.Opaque<ArchiveRequest>()(Schema.Struct({ name: Schema.String, entries: Schema.Array(Schema.Struct({ fileName: Schema.String, source: Schema.Uint8Array, method: Schema.Literals(['store', 'zstd']) })) })) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

await Effect.gen(function* () {
    const port = yield* Effect.fromNullishOr(parentPort);
    const { name, entries } = yield* Schema.decodeUnknownEffect(ArchiveRequest)(workerData);
    const zipped = yield* Effect.forEach(entries, ({ fileName, source, method }) => Effect.tryPromise({ try: () => ZipEntry.create(fileName, source, { method }), catch: BuildError.of({ _tag: 'Failed' }, fileName) }), { concurrency: 'unbounded' });
    const archive = new Uint8Array(yield* Effect.tryPromise({ try: () => arrayBuffer(createZipArchive(zipped)), catch: BuildError.of({ _tag: 'Failed' }, `${name}.zip`) }));
    port.postMessage(archive, [archive.buffer]);
}).pipe(Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export type { ArchiveRequest };
