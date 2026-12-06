import { createReadStream, createWriteStream } from 'node:fs';
import { pipeline } from 'node:stream/promises';
import { parentPort, workerData } from 'node:worker_threads';
import { createZipArchive, ZipEntry } from 'node:zlib';

// --- [TYPES] ---------------------------------------------------------------------------

interface ZipInput {
    readonly name: string;
    readonly source: string;
    readonly mode: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isZipInput = (value: unknown): value is ZipInput => typeof value === 'object' && value !== null && 'name' in value && 'source' in value && 'mode' in value && typeof value.name === 'string' && typeof value.source === 'string' && typeof value.mode === 'number';

const decodeRequest = (raw: unknown): { readonly destination: string; readonly entries: readonly ZipInput[] } => {
    if (typeof raw !== 'object' || raw === null || !('destination' in raw) || !('entries' in raw) || typeof raw.destination !== 'string' || !Array.isArray(raw.entries) || !raw.entries.every(isZipInput)) {
        throw new TypeError('Invalid zip worker request payload');
    }
    return { destination: raw.destination, entries: raw.entries };
};

const openEntries = function* (items: readonly ZipInput[]) {
    for (const { name, source, mode } of items) {
        yield ZipEntry.createStream(name, createReadStream(source), { mode });
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const port = parentPort;
if (port === null) {
    throw new Error('Zip worker started without a parent message port');
}
const { destination, entries } = decodeRequest(workerData);
await pipeline(createZipArchive(openEntries(entries)), createWriteStream(destination));
port.postMessage(true);

// --- [EXPORTS] -------------------------------------------------------------------------

export type { ZipInput };
