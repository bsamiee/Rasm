import { readFile } from 'node:fs/promises';
import { it } from '@effect/vitest';
import { Canvas, createCanvas, loadImage } from '@napi-rs/canvas';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { wasmEncoders } from '@rasm/web-media/ingest/wasm-encoders';
import { ByteSize, Effect } from 'effect';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const installCanvas = () => {
    const close = vi.fn<() => void>();
    vi.stubGlobal('OffscreenCanvas', Canvas);
    vi.stubGlobal('createImageBitmap', async (file: Blob) => Object.assign(await loadImage(new Uint8Array(await file.arrayBuffer())), { close }));
    return close;
};

const coloredImage = () => {
    const canvas = createCanvas(8, 4);
    const context = canvas.getContext('2d');
    context.fillStyle = 'red';
    context.fillRect(0, 0, 4, 4);
    context.fillStyle = 'blue';
    context.fillRect(4, 0, 4, 4);
    return new File([new Uint8Array(canvas.encodeSync('png'))], 'panorama.png', { type: 'image/png' });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'encodes a JPEG XL codestream through the real WASM fallback when the browser cannot encode that format',
    () => {
        installCanvas();
        vi.stubGlobal('fetch', async (input: RequestInfo | URL) => {
            const address = input instanceof Request ? input.url : String(input);
            return address.startsWith('file:') ? new Response(new Uint8Array(await readFile(new URL(address))), { headers: { 'content-type': 'application/wasm' } }) : new Response(null, { status: 404 });
        });
        return Effect.gen(function* () {
            const file = coloredImage();
            const source = yield* Encoder.decode(file, file.name);
            const encoded = yield* Encoder.encode(source, { subject: file.name, width: 8, mime: 'image/jxl', quality: 0.8 });
            const bytes = new Uint8Array(yield* Effect.promise(() => encoded.blob.arrayBuffer()));

            expect([encoded.blob.type, ByteSize.toUnit(encoded.rendition.size, 'B'), encoded.rendition.width, encoded.rendition.height]).toStrictEqual(['image/jxl', bytes.length, 8, 4]);
            expect([...bytes.subarray(0, 2)]).toStrictEqual([255, 10]);
        }).pipe(Effect.scoped, Effect.provide(wasmEncoders));
    },
    30_000,
);
