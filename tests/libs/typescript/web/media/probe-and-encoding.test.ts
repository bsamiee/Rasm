import { readFile } from 'node:fs/promises';
import { it } from '@effect/vitest';
import { Canvas, createCanvas, loadImage } from '@napi-rs/canvas';
import { MediaAsset } from '@rasm/web-media/asset';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { probe } from '@rasm/web-media/ingest/probe';
import { wasmEncoders } from '@rasm/web-media/ingest/wasm-encoders';
import { Placeholder } from '@rasm/web-media/placeholder';
import { Rendition } from '@rasm/web-media/rendition';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Array, ByteSize, Deferred, Duration, Effect, Exit, Fiber, Layer, Number, Option, Predicate, Ref, Schema } from 'effect';
import { Renderer } from 'effect/ui';
import { HtmlLocator, HtmlScene, TestHtmlHost } from 'effect/ui/html/testing';
import { Locator, Story, TestHost } from 'effect/ui/testing';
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

const samplePixel = (blob: Blob, x: number, y: number) =>
    Effect.promise(async () => {
        const decoded = await loadImage(new Uint8Array(await blob.arrayBuffer()));
        const canvas = createCanvas(decoded.width, decoded.height);
        const context = canvas.getContext('2d');
        context.drawImage(decoded, 0, 0);
        return { width: decoded.width, height: decoded.height, rgba: [...context.getImageData(x, y, 1, 1).data] };
    });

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

const canvasHost = (context: { readonly transferFromImageBitmap: (bitmap: ImageBitmap | null) => void } | null) => {
    const base = TestHost.makeHost();
    const canvases = vi.fn<(node: TestHost.TestNode & { width: number; height: number }) => void>();
    const getContext = vi.fn<(id: string) => typeof context>((id) => (id === 'bitmaprenderer' ? context : null));
    const host: Renderer.Host<TestHost.TestNode> = {
        ...base,
        runsMounts: true,
        createElement: (tag, props, parent) => {
            const node = base.createElement(tag, props, parent);
            if (tag !== 'canvas') {
                return node;
            }
            const canvas = Object.assign(node, { width: 0, height: 0, getContext });
            canvases(canvas);
            return canvas;
        },
    };
    return { host, container: host.createElement('div', {}), canvases, getContext };
};

const awaitStatus = (root: Renderer.Root<{ readonly status: string }, never, never>, expected: string): Effect.Effect<{ readonly status: string } | undefined> =>
    Effect.suspend(() => {
        const current = root.model();
        return current?.status === expected ? Effect.succeed(current) : Effect.yieldNow.pipe(Effect.andThen(awaitStatus(root, expected)));
    });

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
        const pixels = yield* Effect.forEach(outputs, ({ rendition, blob }) => samplePixel(blob, 2, 2).pipe(Effect.map(({ rgba }) => ({ rendition: [rendition.width, rendition.height, rendition.mime, ByteSize.toUnit(rendition.size, 'B')], expectedSize: blob.size, rgba }))));

        expect(pixels).toStrictEqual([
            { rendition: [4, 4, 'image/png', pixels[0]?.expectedSize], expectedSize: pixels[0]?.expectedSize, rgba: [255, 0, 0, 255] },
            { rendition: [4, 4, 'image/png', pixels[1]?.expectedSize], expectedSize: pixels[1]?.expectedSize, rgba: [0, 0, 255, 255] },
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

it.live('reuses one scoped Encoder.Surface across encode and sample calls, releases its backing store, and refuses colorSpace mismatch', () => {
    const close = installCanvas();
    const created = vi.fn<(canvas: Canvas) => void>();
    vi.stubGlobal(
        'OffscreenCanvas',
        class extends Canvas {
            constructor(width: number, height: number) {
                super(width, height);
                created(this);
            }
        },
    );
    return Effect.gen(function* () {
        yield* Encoder.formats;
        created.mockClear();
        const file = coloredImage();
        const { sampled, first, second, mismatch, colorSpace } = yield* Effect.scoped(
            Effect.gen(function* () {
                const surface = yield* Encoder.Surface.make({ colorSpace: 'srgb', subject: file.name });
                const source = yield* Encoder.decode(file, file.name);
                const sampledImage = yield* Encoder.sample(source, { max: 4, colorSpace: 'srgb', surface, subject: file.name });
                const firstOut = yield* Encoder.encode(source, { width: 8, mime: 'image/png', colorSpace: 'srgb', surface, subject: file.name });
                const secondOut = yield* Encoder.encode(source, { width: 4, mime: 'image/png', colorSpace: 'srgb', surface, subject: file.name });
                const wrongSpace = yield* Effect.flip(Encoder.encode(source, { width: 4, mime: 'image/png', colorSpace: 'display-p3', surface, subject: file.name }));
                return { sampled: sampledImage, first: firstOut, second: secondOut, mismatch: wrongSpace, colorSpace: surface.colorSpace };
            }),
        );
        const backing = created.mock.calls.map(([canvas]) => canvas);

        expect({ sampled: [sampled.width, sampled.height], encoded: [first.rendition.width, first.rendition.height, second.rendition.width, second.rendition.height], colorSpace }).toStrictEqual({ sampled: [4, 2], encoded: [8, 4, 4, 2], colorSpace: 'srgb' });
        expect(mismatch.reason).toStrictEqual({ _tag: 'Unsupported' });
        expect({ canvases: backing.length, released: [backing[0]?.width, backing[0]?.height] }).toStrictEqual({ canvases: 1, released: [0, 0] });
        expect(close).toHaveBeenCalledOnce();
    });
});

it.live('serializes concurrent fibers sharing one Encoder.Surface without racing canvas dimensions or pixels', () => {
    installCanvas();
    const active = Ref.makeUnsafe(0);
    const peak = Ref.makeUnsafe(0);
    const invocations = Ref.makeUnsafe(0);
    const firstEntered = Deferred.makeUnsafe<void>();
    const releaseFirst = Deferred.makeUnsafe<void>();
    vi.stubGlobal(
        'OffscreenCanvas',
        class extends Canvas {
            constructor(width: number, height: number) {
                super(width, height);
                const toBlob = this.convertToBlob.bind(this);
                Object.assign(this, {
                    convertToBlob: (blobOptions?: ImageEncodeOptions) =>
                        Effect.gen(function* () {
                            const callIndex = yield* Ref.getAndUpdate(invocations, Number.increment);
                            const current = yield* Ref.updateAndGet(active, Number.increment);
                            yield* Ref.update(peak, (best) => Number.max(best, current));
                            if (callIndex === 0) {
                                yield* Deferred.succeed(firstEntered, undefined);
                                yield* Deferred.await(releaseFirst);
                            }
                            const blob = yield* Effect.promise(() => toBlob(blobOptions));
                            yield* Ref.update(active, Number.decrement);
                            return blob;
                        }).pipe(Effect.runPromise),
                });
            }
        },
    );
    return Effect.gen(function* () {
        yield* Encoder.formats;
        yield* Ref.set(invocations, 0);
        const redFile = solidImage({ width: 8, height: 4, fillStyle: 'red', name: 'red.png' });
        const blueFile = solidImage({ width: 4, height: 8, fillStyle: 'blue', name: 'blue.png' });
        const [redOut, blueOut] = yield* Effect.scoped(
            Effect.gen(function* () {
                const surface = yield* Encoder.Surface.make({ colorSpace: 'srgb', subject: 'shared' });
                const [redSource, blueSource] = yield* Effect.all([Encoder.decode(redFile, redFile.name), Encoder.decode(blueFile, blueFile.name)], { concurrency: 'unbounded' });
                const redFiber = yield* Effect.forkChild(Encoder.encode(redSource, { width: 8, mime: 'image/png', colorSpace: 'srgb', surface, subject: redFile.name }));
                const blueFiber = yield* Effect.forkChild(Encoder.encode(blueSource, { width: 4, mime: 'image/png', colorSpace: 'srgb', surface, subject: blueFile.name }));
                yield* Deferred.await(firstEntered);
                yield* Effect.yieldNow;

                expect(yield* Ref.get(active)).toBe(1);

                yield* Deferred.succeed(releaseFirst, undefined);
                return yield* Effect.all([Fiber.join(redFiber), Fiber.join(blueFiber)]);
            }),
        );
        const [redPixel, bluePixel] = yield* Effect.all([samplePixel(redOut.blob, 4, 2), samplePixel(blueOut.blob, 2, 4)], { concurrency: 'unbounded' });

        expect(yield* Ref.get(peak)).toBe(1);
        expect(redPixel).toStrictEqual({ width: 8, height: 4, rgba: [255, 0, 0, 255] });
        expect(bluePixel).toStrictEqual({ width: 4, height: 8, rgba: [0, 0, 255, 255] });
    });
});

it.live('downscales cropped and uncropped captures in Encoder.transcode without decoding unscaled sources', () => {
    const close = vi.fn<() => void>();
    const decode = vi.fn<(...args: readonly unknown[]) => Promise<unknown>>(async (source, a, b, c, d, e) => {
        if (source instanceof Blob) {
            const loaded = await loadImage(new Uint8Array(await source.arrayBuffer()));
            const resizeWidth = Option.liftPredicate(a, (value) => Predicate.isObject(value) && Predicate.hasProperty(value, 'resizeWidth') && Predicate.isNumber(value.resizeWidth)).pipe(
                Option.flatMap((value) => (Predicate.hasProperty(value, 'resizeWidth') && Predicate.isNumber(value.resizeWidth) ? Option.some(value.resizeWidth / loaded.width) : Option.none())),
            );
            const resizeHeight = Option.liftPredicate(a, (value) => Predicate.isObject(value) && Predicate.hasProperty(value, 'resizeHeight') && Predicate.isNumber(value.resizeHeight)).pipe(
                Option.flatMap((value) => (Predicate.hasProperty(value, 'resizeHeight') && Predicate.isNumber(value.resizeHeight) ? Option.some(value.resizeHeight / loaded.height) : Option.none())),
            );
            const scale = resizeWidth.pipe(
                Option.orElse(() => resizeHeight),
                Option.getOrElse(() => 1),
            );
            const out = createCanvas(Number.max(1, Math.round(loaded.width * scale)), Number.max(1, Math.round(loaded.height * scale)));
            out.getContext('2d').drawImage(loaded, 0, 0, out.width, out.height);
            return Object.assign(out, { close });
        }
        if (source instanceof Canvas && Predicate.isNumber(a) && Predicate.isNumber(b) && Predicate.isNumber(c) && Predicate.isNumber(d)) {
            const resizeWidth = Predicate.isObject(e) && Predicate.hasProperty(e, 'resizeWidth') && Predicate.isNumber(e.resizeWidth) ? e.resizeWidth : c;
            const resizeHeight = Predicate.isObject(e) && Predicate.hasProperty(e, 'resizeHeight') && Predicate.isNumber(e.resizeHeight) ? e.resizeHeight : d;
            const out = createCanvas(resizeWidth, resizeHeight);
            out.getContext('2d').drawImage(source, a, b, c, d, 0, 0, out.width, out.height);
            return Object.assign(out, { close });
        }
        throw new Error('unexpected source');
    });
    vi.stubGlobal('OffscreenCanvas', Canvas);
    vi.stubGlobal('createImageBitmap', decode);
    return Effect.gen(function* () {
        const landscape = coloredImage();
        const portraitCanvas = createCanvas(4, 8);
        const portraitContext = portraitCanvas.getContext('2d');
        portraitContext.fillStyle = 'red';
        portraitContext.fillRect(0, 0, 4, 4);
        portraitContext.fillStyle = 'blue';
        portraitContext.fillRect(0, 4, 4, 4);
        const portrait = new File([new Uint8Array(portraitCanvas.encodeSync('png'))], 'portrait.png', { type: 'image/png' });
        const offscreen = new OffscreenCanvas(4, 8);
        const offscreenContext = offscreen.getContext('2d');
        if (offscreenContext !== null) {
            offscreenContext.fillStyle = 'red';
            offscreenContext.fillRect(0, 0, 4, 4);
            offscreenContext.fillStyle = 'blue';
            offscreenContext.fillRect(0, 4, 4, 4);
        }

        const croppedLandscape = yield* Encoder.transcode(landscape, { width: 4, mime: 'image/png', colorSpace: 'srgb', crop: { aspect: 1, focus: Rendition.Focus.make({ x: 0, y: 0.5 }) }, subject: landscape.name });
        const croppedPortrait = yield* Encoder.transcode(portrait, { width: 4, mime: 'image/png', colorSpace: 'srgb', crop: { aspect: 1, focus: Rendition.Focus.make({ x: 0.5, y: 0 }) }, subject: portrait.name });
        const croppedCanvas = yield* Encoder.transcode(offscreen, { width: 4, mime: 'image/png', colorSpace: 'srgb', crop: { aspect: 1, focus: Rendition.Focus.make({ x: 0.5, y: 1 }) }, subject: 'canvas' });
        const uncropped = yield* Encoder.transcode(landscape, { width: 4, mime: 'image/png', colorSpace: 'srgb', subject: landscape.name });
        const [landscapePixel, portraitPixel, canvasPixel] = yield* Effect.all([samplePixel(croppedLandscape.blob, 2, 2), samplePixel(croppedPortrait.blob, 2, 2), samplePixel(croppedCanvas.blob, 2, 2)]);

        expect(decode.mock.calls.map(([, ...rest]) => rest)).toStrictEqual([
            [{ resizeHeight: 4, resizeQuality: 'high' }],
            [{ resizeHeight: 4, resizeQuality: 'high' }],
            [{ resizeWidth: 4, resizeQuality: 'high' }],
            [0, 4, 4, 4, { resizeWidth: 4, resizeHeight: 4, resizeQuality: 'high' }],
            [{ resizeWidth: 4, resizeQuality: 'high' }],
        ]);
        expect([croppedLandscape.rendition.width, croppedLandscape.rendition.height, croppedPortrait.rendition.width, croppedPortrait.rendition.height, uncropped.rendition.width, uncropped.rendition.height]).toStrictEqual([4, 4, 4, 4, 4, 2]);
        expect([landscapePixel, portraitPixel, canvasPixel]).toStrictEqual([
            { width: 4, height: 4, rgba: [255, 0, 0, 255] },
            { width: 4, height: 4, rgba: [255, 0, 0, 255] },
            { width: 4, height: 4, rgba: [0, 0, 255, 255] },
        ]);
        expect(close).toHaveBeenCalledTimes(5);
    });
});

it('renders BitmapCanvas with Alt semantics, status transitions, and no inline object-fit override', () => {
    const first = new Blob([new Uint8Array([1, 2, 3])], { type: 'image/webp' });
    const second = new ArrayBuffer(4);
    const describedAlt = Alt.cases.Described.make({ text: 'Preview of tab' });
    const decorativeAlt = Alt.cases.Decorative.make({});
    const described = HtmlScene.start(BitmapCanvas, { source: first, subject: 'tab-1', alt: describedAlt });
    described.expect(HtmlLocator.role('img', { name: 'Preview of tab' })).toHaveAttributes({ 'data-bitmap-canvas': '', 'data-status': 'pending', 'aria-hidden': false, style: false });

    expect(described.get(Locator.tag('canvas'))).toMatchObject({ mount: { name: 'BitmapCanvasRendering', args: { source: first, subject: 'tab-1' } } });

    const decorative = HtmlScene.start(BitmapCanvas, { source: second, subject: 'tab-2', alt: decorativeAlt });
    decorative.expect(Locator.tag('canvas')).toHaveAttributes({ 'data-bitmap-canvas': '', 'data-status': 'pending', 'aria-hidden': 'true', role: false, 'aria-label': false });

    const story = Story.start(BitmapCanvas, { source: first, subject: 'tab-1', alt: describedAlt }).send({ _tag: 'Loaded' });

    expect(story.current.model).toStrictEqual({ status: 'loaded' });

    story.props({ source: first, subject: 'tab-1', alt: decorativeAlt });

    expect(story.current.model).toStrictEqual({ status: 'loaded' });

    story.props({ source: second, subject: 'tab-2', alt: decorativeAlt });

    expect(story.current.model).toStrictEqual({ status: 'pending' });

    story.send({ _tag: 'FailedLoad' });

    expect(story.current.model).toStrictEqual({ status: 'failed' });
});

it.live('runs BitmapCanvasRendering on bitmaprenderer, cancels stale decodes via switchMap, closes bitmaps, and clears on failure and unmount', () => {
    const firstGate = Promise.withResolvers<ImageBitmap>();
    const secondGate = Promise.withResolvers<ImageBitmap>();
    const firstClose = vi.fn<() => void>();
    const secondClose = vi.fn<() => void>();
    const thirdClose = vi.fn<() => void>();
    const firstBitmap = { width: 120, height: 80, close: firstClose };
    const secondBitmap = { width: 320, height: 200, close: secondClose };
    const thirdBitmap = { width: 64, height: 64, close: thirdClose };
    const firstSource = new Blob([new Uint8Array([1])], { type: 'image/webp' });
    const secondSource = new ArrayBuffer(4);
    const brokenSource = new Blob([new Uint8Array([9])], { type: 'image/webp' });
    const transferFailSource = new Blob([new Uint8Array([7])], { type: 'image/webp' });
    const transferred = vi.fn<(bitmap: ImageBitmap | null) => void>();
    const responses = new Map<ImageBitmapSource, Promise<ImageBitmap>>([
        [firstSource, firstGate.promise],
        [transferFailSource, Promise.resolve(Object.assign(thirdBitmap, {}))],
    ]);
    const firstDecodeStarted = Deferred.makeUnsafe<void>();
    const secondDecodeStarted = Deferred.makeUnsafe<void>();
    const decodeCalls = new Set<number>();
    const decode = vi.fn<(source: ImageBitmapSource) => Promise<ImageBitmap>>((source) => {
        const index = decodeCalls.size;
        decodeCalls.add(index);
        if (index === 0) {
            Deferred.doneUnsafe(firstDecodeStarted, Exit.void);
        }
        if (index === 1) {
            Deferred.doneUnsafe(secondDecodeStarted, Exit.void);
        }
        return responses.get(source) ?? secondGate.promise;
    });
    vi.stubGlobal('createImageBitmap', decode);
    const alt = Alt.cases.Decorative.make({});
    return Effect.gen(function* () {
        const { host, container, canvases, getContext } = canvasHost({ transferFromImageBitmap: transferred });
        const models = yield* Effect.scoped(
            Effect.gen(function* () {
                const root = yield* Renderer.mount(BitmapCanvas, { source: firstSource, subject: 'tab-1', alt }, container);
                yield* Deferred.await(firstDecodeStarted);
                root.setProps({ source: secondSource, subject: 'tab-2', alt });
                yield* Effect.yieldNow;
                firstGate.resolve(Object.assign(firstBitmap, {}));
                yield* Deferred.await(secondDecodeStarted);
                secondGate.resolve(Object.assign(secondBitmap, {}));
                const loaded = yield* awaitStatus(root, 'loaded');
                decode.mockRejectedValueOnce(new Error('corrupt'));
                root.setProps({ source: brokenSource, subject: 'tab-3', alt });
                const failed = yield* awaitStatus(root, 'failed');
                transferred.mockImplementationOnce(() => {
                    throw new Error('detached');
                });
                root.setProps({ source: transferFailSource, subject: 'tab-4', alt });
                const transferFailed = yield* awaitStatus(root, 'failed');
                return { loaded, failed, transferFailed };
            }),
        ).pipe(Effect.provide(Layer.merge(Renderer.layer(host), TestHtmlHost.layer())));
        const unsupported = canvasHost(null);
        const unsupportedModel = yield* Effect.scoped(
            Effect.gen(function* () {
                const root = yield* Renderer.mount(BitmapCanvas, { source: firstSource, subject: 'tab-5', alt }, unsupported.container);
                return yield* awaitStatus(root, 'failed');
            }),
        ).pipe(Effect.provide(Layer.merge(Renderer.layer(unsupported.host), TestHtmlHost.layer())));
        const canvas = canvases.mock.calls[0]?.[0];

        expect(getContext).toHaveBeenCalledWith('bitmaprenderer');
        expect({ models, unsupportedModel, size: [canvas?.width, canvas?.height] }).toStrictEqual({
            models: { loaded: { status: 'loaded' }, failed: { status: 'failed' }, transferFailed: { status: 'failed' } },
            unsupportedModel: { status: 'failed' },
            size: [64, 64],
        });
        expect(transferred.mock.calls).toStrictEqual([[secondBitmap], [null], [thirdBitmap], [null], [null]]);
        expect({ firstClosed: firstClose.mock.calls.length, secondClosed: secondClose.mock.calls.length, thirdClosed: thirdClose.mock.calls.length }).toStrictEqual({ firstClosed: 1, secondClosed: 1, thirdClosed: 1 });
    });
});
