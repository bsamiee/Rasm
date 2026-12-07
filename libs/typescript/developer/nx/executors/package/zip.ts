import { createReadStream, createWriteStream } from 'node:fs';
import { pipeline } from 'node:stream/promises';
import { parentPort, workerData } from 'node:worker_threads';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { Option, Result, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class ZipInput extends Schema.Opaque<ZipInput>()(
    Schema.Struct({
        name: Schema.String,
        source: Schema.String,
        mode: Schema.Finite,
    }),
) {}

class ZipRequest extends Schema.Opaque<ZipRequest>()(
    Schema.Struct({
        destination: Schema.String,
        entries: Schema.Array(ZipInput),
    }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const port = Option.fromNullishOr(parentPort).pipe(
    Result.fromOption(() => new Error('Zip worker started without a parent message port')),
    Result.getOrThrow,
);
const { destination, entries } = Result.getOrThrow(Schema.decodeUnknownResult(ZipRequest)(workerData));
await pipeline(createZipArchive(entries.map(({ name, source, mode }) => ZipEntry.createStream(name, createReadStream(source), { mode }))), createWriteStream(destination));
port.postMessage(true);

// --- [EXPORTS] -------------------------------------------------------------------------

export type { ZipInput };
