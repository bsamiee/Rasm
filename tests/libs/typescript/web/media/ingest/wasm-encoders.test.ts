import { readFile } from 'node:fs/promises';
import { it } from '@effect/vitest';
import { Canvas, createCanvas, loadImage } from '@napi-rs/canvas';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { wasmEncoders } from '@rasm/web-media/ingest/wasm-encoders';
import { ByteSize, Effect } from 'effect';
import { expect, vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'writes a JPEG XL codestream where the canvas cannot encode that format',
    Effect.fnUntraced(
        function* () {
            vi.stubGlobal('OffscreenCanvas', Canvas);
            vi.stubGlobal('createImageBitmap', async (file: Blob) => Object.assign(await loadImage(new Uint8Array(await file.arrayBuffer())), { close: () => undefined }));
            vi.stubGlobal('fetch', async (input: Request | URL | string) => new Response(new Uint8Array(await readFile(new URL(input instanceof Request ? input.url : input))), { headers: { 'content-type': 'application/wasm' } }));
            const source = yield* Encoder.decode(new Blob([new Uint8Array(createCanvas(8, 4).encodeSync('png'))]), 'panorama.png');
            const { rendition, blob } = yield* Encoder.encode(source, { subject: 'panorama.png', width: 8, mime: 'image/jxl', quality: 0.8 });
            const bytes = new Uint8Array(yield* Effect.promise(() => blob.arrayBuffer()));

            expect([rendition.width, rendition.height, ByteSize.toUnit(rendition.size, 'B'), blob.type]).toStrictEqual([8, 4, bytes.length, 'image/jxl']);
            expect([...bytes.subarray(0, 2)]).toStrictEqual([0xff, 0x0a]);
        },
        Effect.scoped,
        Effect.provide(wasmEncoders),
    ),
);
