import { it } from '@effect/vitest';
import { Canvas, createCanvas, loadImage } from '@napi-rs/canvas';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Rendition } from '@rasm/web-media/rendition';
import { ByteSize, Deferred, Effect, Fiber, Match, Number, Ref, Schema } from 'effect';
import { assert, expect, vi } from 'vitest';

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

// --- [COMPOSITION] ---------------------------------------------------------------------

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
                            const current = yield* Ref.updateAndGet(active, Number.increment);
                            yield* Ref.update(peak, (best) => Number.max(best, current));
                            yield* Deferred.succeed(firstEntered, undefined).pipe(Effect.andThen(Deferred.await(releaseFirst)), Effect.when(Ref.getAndUpdate(invocations, Number.increment).pipe(Effect.map((index) => index === 0))));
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
    const resizing = Schema.decodeUnknownSync(Schema.Struct({ resizeWidth: Schema.optionalKey(Schema.Finite), resizeHeight: Schema.optionalKey(Schema.Finite) }));
    const region = Schema.decodeUnknownSync(Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]));
    const decode = vi.fn<(...args: readonly unknown[]) => Promise<unknown>>((source, a, b, c, d, e) =>
        Match.value(source).pipe(
            Match.when(Match.instanceOf(Blob), (blob) =>
                blob
                    .arrayBuffer()
                    .then((bytes) => loadImage(new Uint8Array(bytes)))
                    .then((loaded) => {
                        const { resizeWidth, resizeHeight = loaded.height } = resizing(a);
                        const scale = resizeWidth === undefined ? resizeHeight / loaded.height : resizeWidth / loaded.width;
                        const out = createCanvas(Number.max(1, Math.round(loaded.width * scale)), Number.max(1, Math.round(loaded.height * scale)));
                        out.getContext('2d').drawImage(loaded, 0, 0, out.width, out.height);
                        return Object.assign(out, { close });
                    }),
            ),
            Match.when(Match.instanceOf(Canvas), (canvas) =>
                Promise.try(() => {
                    const [x, y, width, height] = region([a, b, c, d]);
                    const { resizeWidth = width, resizeHeight = height } = resizing(e);
                    const out = createCanvas(resizeWidth, resizeHeight);
                    out.getContext('2d').drawImage(canvas, x, y, width, height, 0, 0, out.width, out.height);
                    return Object.assign(out, { close });
                }),
            ),
            Match.orElse(() => Promise.reject(new Error('unexpected source'))),
        ),
    );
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
        assert.isNotNull(offscreenContext);
        offscreenContext.fillStyle = 'red';
        offscreenContext.fillRect(0, 0, 4, 4);
        offscreenContext.fillStyle = 'blue';
        offscreenContext.fillRect(0, 4, 4, 4);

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
