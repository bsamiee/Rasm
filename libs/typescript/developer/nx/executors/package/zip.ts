import { createReadStream, createWriteStream } from 'node:fs';
import { pipeline } from 'node:stream/promises';
import { parentPort, workerData } from 'node:worker_threads';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { Option, Result, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const port = Option.getOrThrow(Option.fromNullishOr(parentPort));
const { destination, entries } = Result.getOrThrow(Schema.decodeUnknownResult(Schema.Struct({ destination: Schema.String, entries: Schema.Array(Schema.Struct({ name: Schema.String, source: Schema.String, mode: Schema.Finite })) }))(workerData));
await pipeline(createZipArchive(entries.map(({ name, source, mode }) => ZipEntry.createStream(name, createReadStream(source), { mode }))), createWriteStream(destination));
port.postMessage(true);
