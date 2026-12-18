import { it } from '@effect/vitest';
import { Canvas, createCanvas, loadImage } from '@napi-rs/canvas';
import { MediaAsset } from '@rasm/web-media/asset';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { probe } from '@rasm/web-media/ingest/probe';
import { Placeholder } from '@rasm/web-media/placeholder';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Duration, Effect, Number, Option, Schema } from 'effect';
import { thumbHashToAverageRGBA } from 'thumbhash';
import { expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SAMPLE_RATE = 8000;
const ladder = Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 4, maximum: 8 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jpeg' }] });
const options = { ladder, concurrency: 1, buckets: 4 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const installCanvas = () => {
    const close = vi.fn<() => void>();
    vi.stubGlobal('OffscreenCanvas', Canvas);
    vi.stubGlobal('createImageBitmap', async (file: Blob) => Object.assign(await loadImage(new Uint8Array(await file.arrayBuffer())), { close }));
    return close;
};

const solidImage = ({ width, height, fillStyle, name }: { readonly width: number; readonly height: number; readonly fillStyle: string; readonly name: string }) => {
    const canvas = createCanvas(width, height);
    const context = canvas.getContext('2d');
    context.fillStyle = fillStyle;
    context.fillRect(0, 0, width, height);
    return new File([new Uint8Array(canvas.encodeSync('png'))], name, { type: 'image/png' });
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
    fields.setUint32(24, SAMPLE_RATE, true);
    fields.setUint32(28, SAMPLE_RATE * 2, true);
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

it.live('produces a ThumbHash whose decoded aspect, alpha and average color agree with a solid translucent source and caps oversized images', () => {
    installCanvas();
    return Effect.gen(function* () {
        const result = yield* probe(solidImage({ width: 20, height: 10, fillStyle: 'rgba(51, 102, 204, 0.5)', name: 'translucent.png' }), options);
        const asset = yield* Effect.fromOption(Option.liftPredicate(result.asset, MediaAsset.guards.image));
        const placeholder = yield* Effect.fromOption(Option.fromUndefinedOr(asset.placeholder));
        const received = yield* Schema.decodeEffect(Placeholder)(yield* Schema.encodeEffect(Placeholder)(placeholder));
        const average = thumbHashToAverageRGBA(received.hash);
        const png = yield* Effect.promise(() => loadImage(received.dataUrl()));
        const large = yield* probe(solidImage({ width: 160, height: 80, fillStyle: 'rgb(51, 102, 204)', name: 'large.png' }), options);
        const largeAsset = yield* Effect.fromOption(Option.liftPredicate(large.asset, MediaAsset.guards.image));

        expect(received.ratio()).toBeCloseTo(2, 0);
        expect([average.r, average.g, average.b, average.a].map(Number.round(1))).toStrictEqual([0.2, 0.4, 0.8, 0.5]);
        expect(received.average()).toBe(`color(srgb ${average.r} ${average.g} ${average.b} / ${average.a})`);
        expect(png.width / png.height).toBeCloseTo(2, 0);
        expect(largeAsset.placeholder?.ratio()).toBeCloseTo(2, 0);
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
