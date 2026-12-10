import { readFile } from 'node:fs/promises';
import { it } from '@effect/vitest';
import { Canvas, createCanvas, loadImage } from '@napi-rs/canvas';
import { MediaAsset } from '@rasm/web-media/asset';
import { encodePlaceholder } from '@rasm/web-media/ingest/encode-placeholder';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { probe } from '@rasm/web-media/ingest/probe';
import { wasmEncoders } from '@rasm/web-media/ingest/wasm-encoders';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Placeholder } from '@rasm/web-media/placeholder';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, ByteSize, Duration, Effect, Number, Option, Result, Schema } from 'effect';
import { RpcTest } from 'effect/rpc';
import { thumbHashToAverageRGBA } from 'thumbhash';
import { expect, onTestFinished, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sampleRate = 8000;
const ladder = Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 4, maximum: 8 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jpeg' }] });
const options = { ladder, concurrency: 1, buckets: 4 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const installCanvas = () => {
    const close = vi.fn<() => void>();
    vi.stubGlobal('OffscreenCanvas', Canvas);
    vi.stubGlobal('createImageBitmap', async (file: Blob) => Object.assign(await loadImage(new Uint8Array(await file.arrayBuffer())), { close }));
    onTestFinished(() => {
        vi.unstubAllGlobals();
    });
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

const waveFile = (samples: readonly number[]) => {
    const header = new ArrayBuffer(44);
    const fields = new DataView(header);
    const bytes = new Uint8Array(header);
    const ascii = new TextEncoder();
    const size = samples.length * Int16Array.BYTES_PER_ELEMENT;
    bytes.set(ascii.encode('RIFF'), 0);
    fields.setUint32(4, 36 + size, true);
    bytes.set(ascii.encode('WAVEfmt '), 8);
    fields.setUint32(16, 16, true);
    fields.setUint16(20, 1, true);
    fields.setUint16(22, 1, true);
    fields.setUint32(24, sampleRate, true);
    fields.setUint32(28, sampleRate * 2, true);
    fields.setUint16(32, 2, true);
    fields.setUint16(34, 16, true);
    bytes.set(ascii.encode('data'), 36);
    fields.setUint32(40, size, true);
    const frames = new ArrayBuffer(size);
    const pcm = new DataView(frames);
    samples.forEach((value, index) => pcm.setInt16(index * 2, value, true));
    return new File([header, frames], 'levels.wav', { type: 'audio/wav' });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('produces a ThumbHash whose decoded aspect, alpha and average color agree with a solid translucent source', async () => {
    const image: ImageData = { width: 20, height: 10, colorSpace: 'srgb', data: Uint8ClampedArray.from(Array.makeBy(200, () => [51, 102, 204, 128]).flat()) };
    const placeholder = Result.getOrThrow(encodePlaceholder(image));
    const wire = Schema.encodeSync(Placeholder)(placeholder);
    const received = Schema.decodeSync(Placeholder)(wire);
    const average = thumbHashToAverageRGBA(received.hash);
    const png = await loadImage(received.dataUrl());

    expect(received.ratio()).toBeCloseTo(2, 0);
    expect([average.r, average.g, average.b, average.a].map(Number.round(1))).toStrictEqual([0.2, 0.4, 0.8, 0.5]);
    expect(received.average()).toBe(`color(srgb ${average.r} ${average.g} ${average.b} / ${average.a})`);
    expect(png.width / png.height).toBeCloseTo(2, 0);
});

it('refuses ThumbHash inputs above the supported dimensions rather than returning broken placeholder bytes', () => {
    const width = 101;
    const image: ImageData = { width, height: 1, colorSpace: 'srgb', data: new Uint8ClampedArray(width * 4) };

    expect(Result.getFailure(encodePlaceholder(image))).toStrictEqual(Option.some(expect.objectContaining({ reason: { _tag: 'Unsupported' } })));
});

it.live('crops real image pixels around opposite focal points and reports the actual encoded size and dimensions', () => {
    const close = installCanvas();
    return Effect.gen(function* () {
        const file = coloredImage();
        const outputs = yield* Effect.scoped(
            Effect.gen(function* () {
                const source = yield* Encoder.decode(file, file.name);
                return yield* Effect.forEach([0, 1], (x) => Encoder.encode(source, { subject: file.name, width: 4, mime: 'image/png', crop: { aspect: 1, focus: Rendition.Focus.make({ x, y: 0.5 }) } }));
            }),
        );
        const pixels = yield* Effect.forEach(outputs, ({ rendition, blob }) =>
            Effect.promise(async () => {
                expect([rendition.width, rendition.height, rendition.mime, ByteSize.toUnit(rendition.size, 'B')]).toStrictEqual([4, 4, 'image/png', blob.size]);

                const decoded = await loadImage(new Uint8Array(await blob.arrayBuffer()));
                const canvas = createCanvas(decoded.width, decoded.height);
                const context = canvas.getContext('2d');
                context.drawImage(decoded, 0, 0);
                return [...context.getImageData(2, 2, 1, 1).data];
            }),
        );

        expect(pixels).toStrictEqual([
            [255, 0, 0, 255],
            [0, 0, 255, 255],
        ]);
        expect(close).toHaveBeenCalledOnce();
    });
});

it.live('prunes alternative renditions that exceed the original file size, even at smaller widths, and preserves a valid placeholder', () => {
    const close = installCanvas();
    const decoderClosed = vi.fn<() => void>();
    const frameClosed = vi.fn<() => void>();
    vi.stubGlobal(
        'ImageDecoder',
        class {
            static readonly isTypeSupported = (mime: string) => Promise.resolve(mime === 'image/png');
            readonly frame = { colorSpace: { transfer: 'pq' }, close: frameClosed };
            readonly decode = () => Promise.resolve({ image: this.frame });
            readonly close = decoderClosed;
        },
    );
    return Effect.gen(function* () {
        const file = coloredImage();
        const candidate = yield* Effect.scoped(Encoder.decode(file, file.name).pipe(Effect.flatMap((source) => Encoder.encode(source, { width: 4, mime: 'image/jpeg', subject: file.name }))));

        expect(candidate.blob.size).toBeGreaterThanOrEqual(file.size);

        const result = yield* probe(file, options);
        const asset = yield* Effect.fromOption(Option.liftPredicate(result.asset, MediaAsset.guards.image));

        expect([asset.width, asset.height, asset.renditions, result.encoded]).toStrictEqual([8, 4, [], []]);
        expect(asset.placeholder?.ratio()).toBeCloseTo(2, 0);
        expect(asset.dynamicRange).toStrictEqual({ _tag: 'High', transfer: 'pq' });
        expect({ bitmaps: close.mock.calls.length, decoder: decoderClosed.mock.calls.length, frame: frameClosed.mock.calls.length }).toStrictEqual({ bitmaps: 2, decoder: 1, frame: 1 });
    });
});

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

it.effect('derives bucket maxima from actual PCM frames, with normalized signed amplitude and silence', () =>
    Effect.gen(function* () {
        const file = waveFile([0, 8192, -32_768, 0, 16_384, -8192, 0, 0]);
        const result = yield* probe(file, options);
        const asset = yield* Effect.fromOption(Option.liftPredicate(result.asset, MediaAsset.guards.audio));

        expect([Duration.toMillis(asset.duration), [...asset.peaks], result.encoded]).toStrictEqual([1, [64, 255, 128, 0], []]);
        expect(asset.codecs).toStrictEqual(['pcm-s16']);
    }),
);

it.effect('generates zero peaks for a silent PCM file rather than dividing by zero', () =>
    Effect.gen(function* () {
        const result = yield* probe(waveFile(Array.makeBy(8, () => 0)), options);
        const asset = yield* Effect.fromOption(Option.liftPredicate(result.asset, MediaAsset.guards.audio));

        expect([...asset.peaks]).toStrictEqual([0, 0, 0, 0]);
    }),
);

it.effect('refuses unsupported file families and distinguishes malformed audio from unsupported formats', () =>
    Effect.gen(function* () {
        const unsupported = yield* Effect.flip(probe(new File(['text'], 'sheet.pdf', { type: 'application/pdf' }), options));
        const unreadable = yield* Effect.flip(probe(new File(['not PCM'], 'broken.wav', { type: 'audio/wav' }), options));

        expect([unsupported.reason, unreadable.reason]).toStrictEqual([{ _tag: 'Unsupported' }, { _tag: 'Unreadable' }]);
    }),
);

it.effect('runs real probing through the ingest RPC contract and preserves typed refusal reasons', () =>
    Effect.gen(function* () {
        const client = yield* RpcTest.makeClient(IngestWorker.Rpcs);
        const file = waveFile([0, 8192, -32_768, 0, 16_384, -8192, 0, 0]);
        const { asset, encoded } = yield* client.probe({ file, ...options });

        expect(yield* Schema.encodeEffect(MediaAsset)(asset)).toStrictEqual({ kind: 'audio', mime: 'audio/wav', duration: 1, codecs: ['pcm-s16'], peaks: 'QP+AAA==' });
        expect(encoded).toStrictEqual([]);
        expect((yield* Effect.flip(client.probe({ file: new File(['plain'], 'draft.txt', { type: 'text/plain' }), ...options }))).reason).toStrictEqual({ _tag: 'Unsupported' });
    }).pipe(Effect.provide(IngestWorker.Rpcs.toLayer({ probe: ({ file, ...request }) => probe(file, request) }))),
);

it('checks worker requests at the wire boundary before scheduling invalid work', () => {
    const rpc = Option.getOrThrow(Option.fromUndefinedOr(IngestWorker.Rpcs.requests.get('probe')));
    const file = waveFile([0, 1]);
    const decode = Schema.decodeUnknownSync(rpc.payloadSchema);

    expect(decode({ file, ...options })).toMatchObject({ file, concurrency: 1, buckets: 4 });
    expect(() => decode({ file, ...options, buckets: 0 })).toThrow(Schema.SchemaError);
    expect(() => decode({ file, ...options, concurrency: -1 })).toThrow(Schema.SchemaError);
});
