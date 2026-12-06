import { buffer } from 'node:stream/consumers';
import { parentPort, workerData } from 'node:worker_threads';
import { createZipArchive, ZipEntry } from 'node:zlib';

// --- [TYPES] ---------------------------------------------------------------------------

interface ArchiveEntry {
    readonly fileName: string;
    readonly source: Uint8Array;
    readonly method: 'store' | 'zstd';
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRecord = (value: unknown): value is Readonly<Record<string, unknown>> => typeof value === 'object' && value !== null;

const isEntry = (value: unknown): value is ArchiveEntry => isRecord(value) && typeof value['fileName'] === 'string' && value['source'] instanceof Uint8Array && (value['method'] === 'store' || value['method'] === 'zstd');

const decodeRequest = (value: unknown): { readonly name: string; readonly entries: readonly ArchiveEntry[] } => {
    if (!isRecord(value) || typeof value['name'] !== 'string' || !Array.isArray(value['entries']) || !value['entries'].every(isEntry)) {
        throw new TypeError('invalid archive worker payload');
    }
    return { name: value['name'], entries: value['entries'] };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

if (parentPort === null) {
    throw new Error('archive worker requires a parent port');
}

const { name, entries } = decodeRequest(workerData);
const zipped = await Promise.all(
    entries.map(({ fileName, source, method }) =>
        ZipEntry.create(fileName, source, { method }).catch((error: unknown) => {
            throw new Error(`${fileName} failed to compress into ${name}.zip`, { cause: error });
        }),
    ),
);
const archive = await buffer(createZipArchive(zipped)).catch((error: unknown) => {
    throw new Error(`${name}.zip failed to serialize its ${zipped.length} entries`, { cause: error });
});
parentPort.postMessage(archive, archive.buffer instanceof ArrayBuffer && archive.byteOffset === 0 && archive.byteLength === archive.buffer.byteLength ? [archive.buffer] : []);

// --- [EXPORTS] -------------------------------------------------------------------------

export type { ArchiveEntry };
