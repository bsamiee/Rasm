import { Color } from '@rasm/color/color';
import { Raster } from '@rasm/color/image/raster';
import { Array, ByteSize, Duration, Effect, Function, Match, Number, Option, Predicate, Record, Result, Schema, Stream, Struct, type Types } from 'effect';
import { ALL_FORMATS, AudioSampleSink, BlobSource, CanvasSink, Input, type InputTrack } from 'mediabunny';
import { rgbaToThumbHash } from 'thumbhash';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import { Encoder } from '#/ingest/encoder';
import { Placeholder } from '#/placeholder';
import { Rendition } from '#/rendition';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOUDEST = 2 ** (8 * Uint8Array.BYTES_PER_ELEMENT) - 1;

// --- [OPERATIONS] ----------------------------------------------------------------------

const { High, Standard } = MediaAsset.cases.video.fields.dynamicRange.cases;
const isHighTransfer = Schema.is(High.fields.transfer);
const isImageMime = Schema.is(MediaAsset.cases.image.fields.mime);
const isVideoMime = Schema.is(MediaAsset.cases.video.fields.mime);
const isAudioMime = Schema.is(MediaAsset.cases.audio.fields.mime);

const classifyTransfer = Match.type<VideoTransferCharacteristics | null | undefined>().pipe(
    Match.when(isHighTransfer, (signal) => High.make({ transfer: signal })),
    Match.orElse(() => Standard.make({})),
);

const ranged = ({ transfer }: VideoColorSpaceInit) => classifyTransfer(transfer);

const encodePlaceholder = (image: ImageData): Result.Result<Placeholder, MediaError> =>
    Result.gen(function* () {
        const raster = yield* Result.mapError(Raster.fromImageData(image), (cause) => MediaError.of({ _tag: 'Unsupported' }, cause.subject, cause));
        const { width, height, data } = raster.to(Color.gamuts.sRGB.space);
        const ratio = Raster.scale(Uint8ClampedArray.of()) / Raster.scale(data);
        const rgba = Uint8ClampedArray.from(data, (sample) => sample * ratio);
        return Placeholder.make({ hash: yield* Result.try({ try: () => rgbaToThumbHash(width, height, rgba), catch: MediaError.from({ _tag: 'Unsupported' }, Placeholder.identifier) }) });
    });

const pictured = Effect.fnUntraced(function* (source: ImageBitmap, { ladder, concurrency, subject, original }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency; readonly subject: string; readonly original: Option.Option<{ readonly mime: string; readonly size: number }> }) {
    const primary = yield* Encoder.Surface.make({ subject });
    const image = yield* Encoder.sample(source, { max: 100, surface: primary, subject });
    const placeholder = yield* Effect.fromResult(encodePlaceholder(image));
    const ladders = yield* Effect.forEach(
        ladder.formats,
        Effect.fnUntraced(function* (format, index) {
            const surface = index === 0 ? primary : yield* Encoder.Surface.make({ subject });
            return yield* Stream.runCollect(
                Stream.unfold(
                    original.pipe(
                        Option.filter(({ mime }) => mime === format.mime),
                        Option.map(({ size }): Pick<Rendition, 'width' | 'size'> => ({ width: source.width, size: ByteSize.bytes(size) })),
                        Option.toArray,
                    ),
                    (rungs) =>
                        Option.match(Rendition.next(ladder, source.width, rungs), {
                            onNone: () => Effect.undefined,
                            onSome: (width) => Effect.map(Encoder.encode(source, { ...format, width, surface, subject }), (encoded) => [encoded, Array.append(rungs, encoded.rendition)] as const),
                        }),
                ),
            );
        }, Effect.scoped),
        { concurrency },
    );
    return { placeholder, encoded: Array.flatten(ladders).filter(({ blob }) => !Option.exists(original, ({ size }) => blob.size >= size)) };
}, Effect.scoped);

const timedTrack = Effect.fnUntraced(function* <T extends InputTrack>(file: File, primary: (input: Input) => Promise<T | null>) {
    const unreadable = MediaError.from({ _tag: 'Unreadable' }, file.name);
    const read = <A>(step: () => Promise<A>) => Effect.tryPromise({ try: step, catch: unreadable });
    const input = yield* Effect.acquireDisposable(Effect.sync(() => new Input({ source: new BlobSource(file), formats: ALL_FORMATS })));
    const track = yield* Effect.filterOrFail(
        read(() => primary(input)),
        Predicate.isNotNull,
        () => unreadable(),
    );
    const fields = yield* Effect.all(
        {
            start: read(() => track.getFirstTimestamp()),
            duration: Effect.map(
                read(() => input.computeDuration()),
                Duration.seconds,
            ),
            codecs: read(() => input.getTracks()).pipe(
                Effect.flatMap((tracks) =>
                    Effect.filterMapEffect(tracks, (each) =>
                        Effect.map(
                            read(() => each.getCodecParameterString()),
                            Result.fromNullishOr(Function.constVoid),
                        ),
                    ),
                ),
                Effect.map(Array.dedupe),
            ),
        },
        { concurrency: 'unbounded' },
    );
    return { track, ...fields, decodes: read(() => track.canDecode()), read, unreadable };
});

const probeByType = Match.type<string>().pipe(
    Match.when(
        isImageMime,
        (mime) =>
            (file: File, { ladder, concurrency }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency; readonly buckets: number }) =>
                Effect.gen(function* () {
                    const unreadable = MediaError.from({ _tag: 'Unreadable' }, file.name);
                    const read = <A>(step: () => Promise<A>) => Effect.tryPromise({ try: step, catch: unreadable });
                    const { source, dynamicRange } = yield* Effect.all(
                        {
                            source: Encoder.decode(file, file.name),
                            dynamicRange: Effect.gen(function* () {
                                const decoder = yield* Effect.acquireRelease(Effect.try({ try: () => new ImageDecoder({ data: file.stream(), type: mime }), catch: unreadable }), (opened) => Effect.sync(() => opened.close()));
                                const { image } = yield* Effect.acquireRelease(
                                    read(() => decoder.decode()),
                                    ({ image: frame }) => Effect.sync(() => frame.close()),
                                );
                                return ranged(image.colorSpace);
                            }).pipe(Effect.scoped, Effect.when(Predicate.hasProperty(globalThis, 'ImageDecoder') ? read(() => ImageDecoder.isTypeSupported(mime)) : Effect.succeed(false))),
                        },
                        { concurrency: 'unbounded' },
                    );
                    const { placeholder, encoded } = yield* pictured(source, { ladder, concurrency, subject: file.name, original: Option.some({ mime, size: file.size }) });
                    return {
                        asset: yield* Effect.mapError(
                            MediaAsset.cases.image.makeEffect({
                                mime,
                                width: source.width,
                                height: source.height,
                                ...Record.getSomes({ dynamicRange }),
                                placeholder,
                                renditions: encoded.map(({ rendition }) => rendition),
                            }),
                            unreadable,
                        ),
                        encoded,
                    };
                }),
    ),
    Match.when(
        isVideoMime,
        (mime) =>
            (file: File, { ladder, concurrency }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency; readonly buckets: number }) =>
                Effect.gen(function* () {
                    const { track, start, decodes, read, unreadable, ...fields } = yield* timedTrack(file, (input) => input.getPrimaryVideoTrack());
                    const framed = yield* Effect.all(
                        {
                            width: read(() => track.getDisplayWidth()),
                            height: read(() => track.getDisplayHeight()),
                            dynamicRange: Effect.map(
                                read(() => track.getColorSpace()),
                                ranged,
                            ),
                        },
                        { concurrency: 'unbounded' },
                    );
                    const still = yield* Effect.gen(function* () {
                        const sink = new CanvasSink(track, { alpha: yield* read(() => track.canBeTransparent()) });
                        const { canvas } = yield* Effect.filterOrFail(
                            read(() => sink.getCanvas((start + Duration.toSeconds(fields.duration)) / 2)),
                            Predicate.isNotNull,
                            () => unreadable(),
                        );
                        return yield* pictured(yield* Encoder.decode(canvas, file.name), { ladder, concurrency, subject: file.name, original: Option.none() });
                    }).pipe(Effect.when(decodes));
                    const asset = yield* Effect.mapError(
                        MediaAsset.cases.video.makeEffect({
                            mime,
                            ...framed,
                            ...fields,
                            ...Option.match(still, { onNone: () => ({ poster: [] }), onSome: ({ placeholder, encoded }) => ({ placeholder, poster: encoded.map(({ rendition }) => rendition) }) }),
                        }),
                        unreadable,
                    );
                    return { asset, encoded: still.pipe(Option.map(Struct.get('encoded')), Option.getOrElse(Array.empty)) };
                }),
    ),
    Match.when(
        isAudioMime,
        (mime) =>
            (file: File, { buckets }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency; readonly buckets: number }) =>
                Effect.gen(function* () {
                    const { track, start, decodes, unreadable, ...fields } = yield* timedTrack(file, (input) => input.getPrimaryAudioTrack());
                    const span = Duration.toSeconds(fields.duration) - start;
                    const peaks = yield* Stream.fromAsyncIterable(new AudioSampleSink(track).samples(), unreadable).pipe(
                        Stream.mapEffect((held) =>
                            Effect.acquireDisposable(Effect.succeed(held)).pipe(
                                Effect.map((sample) => {
                                    const channels = sample.numberOfChannels;
                                    const data = new Float32Array(sample.allocationSize({ planeIndex: 0, format: 'f32' }) / Float32Array.BYTES_PER_ELEMENT);
                                    sample.copyTo(data, { planeIndex: 0, format: 'f32' });
                                    const bucketOf = (frame: number) => Number.clamp(Math.floor(((sample.timestamp - start + frame / sample.sampleRate) / span) * buckets), { minimum: 0, maximum: buckets - 1 });
                                    const frameOf = (bucket: number) => Math.ceil(((bucket * span) / buckets + start - sample.timestamp) * sample.sampleRate);
                                    return Array.range(bucketOf(0), bucketOf(sample.numberOfFrames - 1)).map(
                                        (bucket) => [bucket, data.subarray(Number.max(0, frameOf(bucket)) * channels, Number.min(sample.numberOfFrames, frameOf(bucket + 1)) * channels).reduce((peak, value) => Number.max(peak, Math.abs(value)), 0)] as const,
                                    );
                                }),
                                Effect.scoped,
                            ),
                        ),
                        Stream.flattenIterable,
                        Stream.groupAdjacentBy(([bucket]) => bucket),
                        Stream.map(
                            ([bucket, group]) =>
                                [
                                    bucket,
                                    Array.max(
                                        Array.map(group, ([, level]) => level),
                                        Number.Order,
                                    ),
                                ] as const,
                        ),
                        Stream.runCollect,
                        Effect.map((entries) => {
                            const levelled = new Map(entries);
                            const peak = Array.match(entries, {
                                onEmpty: () => 0,
                                onNonEmpty: (items) => Number.ReducerMax.combineAll(Array.map(items, ([, level]) => level)),
                            });
                            return Uint8Array.from({ length: buckets }, (_, bucket) => Math.round(Option.getOrElse(Number.divide(levelled.get(bucket) ?? 0, peak), () => 0) * LOUDEST));
                        }),
                        Effect.when(decodes),
                    );
                    return { asset: yield* Effect.mapError(MediaAsset.cases.audio.makeEffect({ mime, ...fields, peaks: Option.getOrElse(peaks, () => new Uint8Array()) }), unreadable), encoded: [] };
                }),
    ),
    Match.orElse(() => (file: File) => MediaError.of({ _tag: 'Unsupported' }, file.name)),
);

const probeFn = Effect.fn('probe')(function* (file: File, options: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency; readonly buckets: number }) {
    return yield* probeByType(file.type)(file, options);
}, Effect.scoped);

const probe = Object.assign(probeFn, { encodePlaceholder });

// --- [EXPORTS] -------------------------------------------------------------------------

export { probe };
