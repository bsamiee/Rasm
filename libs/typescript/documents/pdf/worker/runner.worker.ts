import { runMain } from '@effect/platform-browser/BrowserRuntime';
import { layer } from '@effect/platform-browser/BrowserWorkerRunner';
import { Effect } from 'effect';
import { PdfDocument } from '#/document';
import { Paddle } from '#/ocr/paddle';
import { DocumentWorker } from '#/worker/document';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(
    DocumentWorker.serve({
        runner: layer,
        openBlob: (blob, options) =>
            PdfDocument.open(
                {
                    size: blob.size,
                    read: (memory, offset, length, position) => {
                        const bytes = new Uint8Array(new FileReaderSync().readAsArrayBuffer(blob.slice(position, position + length)));
                        memory.set(bytes, offset);
                        return bytes.length;
                    },
                },
                options,
            ),
        paddleLayer: Paddle.layer,
    }).pipe(Effect.ensuring(Effect.sync(() => globalThis.close()))),
);
