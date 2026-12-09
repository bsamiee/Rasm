import { Array, ByteSize, Duration, Effect, Function, Match, Number, Option, Order, Predicate, Result, Schema, Stream, type Types } from 'effect';
import { ALL_FORMATS, AudioSampleSink, BlobSource, CanvasSink, Input, type InputTrack } from 'mediabunny';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import { encodePlaceholder } from '#/ingest/encode-placeholder';
import { Encoder } from '#/ingest/encoder';
import { Rendition } from '#/rendition';

// --- [CONSTANTS] -----------------------------------------------------------------------

const loudest = 2 ** (8 * Uint8Array.BYTES_PER_ELEMENT) - 1;

// --- [OPERATIONS] ----------------------------------------------------------------------

const { High, Standard } = MediaAsset.cases.video.fields.dynamicRange.cases;
const ranged = ({ transfer }: VideoColorSpaceInit) =>
    Match.value(transfer).pipe(
        Match.when(Schema.is(High.fields.transfer), (signal) => High.make({ transfer: signal })),
        Match.orElse(() => Standard.make({})),
    );

const pictured = Effect.fnUntraced(function* (source: ImageBitmap, { ladder, concurrency, subject, original }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency; readonly subject: string; readonly original: Option.Option<{ readonly mime: string; readonly size: number }> }) {
    const scale = Math.min(1, 100 / Math.max(source.width, source.height));
    const sample = new OffscreenCanvas(Math.max(1, Math.round(source.width * scale)), Math.max(1, Math.round(source.height * scale)));
    const context = yield* Effect.mapError(Effect.fromNullishOr(sample.getContext('2d', { colorSpace: 'display-p3' })), MediaError.from({ _tag: 'Unsupported' }, subject));
    context.imageSmoothingQuality = 'high';
    context.drawImage(source, 0, 0, sample.width, sample.height);
    const placeholder = yield* Effect.fromResult(encodePlaceholder(context.getImageData(0, 0, sample.width, sample.height)));
    const ladders = yield* Effect.forEach(
        ladder.formats,
        (format) =>
            Stream.runCollect(
                Stream.unfold(
                    original.pipe(
                        Option.filter(({ mime }) => mime === format.mime),
                        Option.match({ onNone: (): readonly Pick<Rendition, 'width' | 'size'>[] => [], onSome: ({ size }) => [{ width: source.width, size: ByteSize.bytes(size) }] }),
                    ),
                    (rungs) =>
                        Option.match(Rendition.next(ladder, source.width, rungs), {
                            onNone: () => Effect.undefined,
                            onSome: (width) => Effect.map(Encoder.encode(source, { ...format, width, subject }), (encoded) => [encoded, [...rungs, encoded.rendition]] as const),
                        }),
                ),
            ),
        { concurrency },
    );
    return { placeholder, encoded: Array.flatten(ladders).filter(({ blob }) => !Option.exists(original, ({ size }) => blob.size >= size)) };
});

const probe = Effect.fn('probe')(function* (file: File, { ladder, concurrency, buckets }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency; readonly buckets: number }) {
    const unreadable = MediaError.from({ _tag: 'Unreadable' }, file.name);
    const read = <A>(step: () => Promise<A>) => Effect.tryPromise({ try: step, catch: unreadable });
    const timed = Effect.fnUntraced(function* <T extends InputTrack>(primary: (input: Input) => Promise<T | null>) {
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
        return { track, ...fields, decodes: read(() => track.canDecode()) };
    });
    return yield* Match.value(file.type).pipe(
        Match.when(Schema.is(MediaAsset.cases.image.fields.mime), (mime) =>
            Effect.gen(function* () {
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
                            ...dynamicRange.pipe(
                                Option.map((range) => ({ dynamicRange: range })),
                                Option.getOrUndefined,
                            ),
                            placeholder,
                            renditions: encoded.map(({ rendition }) => rendition),
                        }),
                        unreadable,
                    ),
                    encoded,
                };
            }),
        ),
        Match.when(Schema.is(MediaAsset.cases.video.fields.mime), (mime) =>
            Effect.gen(function* () {
                const { track, start, decodes, ...fields } = yield* timed((input) => input.getPrimaryVideoTrack());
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
                return { asset, encoded: Option.match(still, { onNone: () => [], onSome: ({ encoded }) => encoded }) };
            }),
        ),
        Match.when(Schema.is(MediaAsset.cases.audio.fields.mime), (mime) =>
            Effect.gen(function* () {
                const { track, start, decodes, ...fields } = yield* timed((input) => input.getPrimaryAudioTrack());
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
                                return Array.range(bucketOf(0), bucketOf(sample.numberOfFrames - 1)).map((bucket) => [bucket, data.subarray(Math.max(0, frameOf(bucket)) * channels, Math.min(sample.numberOfFrames, frameOf(bucket + 1)) * channels).reduce((peak, value) => Math.max(peak, Math.abs(value)), 0)] as const);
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
                                    Order.Number,
                                ),
                            ] as const,
                    ),
                    Stream.runCollect,
                    Effect.map((entries) => {
                        const levelled = new Map(entries);
                        const peak = Array.reduce(entries, 0, (held, [, level]) => Math.max(held, level));
                        return Uint8Array.from({ length: buckets }, (_, bucket) => Math.round(Option.getOrElse(Number.divide(levelled.get(bucket) ?? 0, peak), () => 0) * loudest));
                    }),
                    Effect.when(decodes),
                );
                return { asset: yield* Effect.mapError(MediaAsset.cases.audio.makeEffect({ mime, ...fields, peaks: Option.getOrElse(peaks, () => new Uint8Array()) }), unreadable), encoded: [] };
            }),
        ),
        Match.orElse(() => MediaError.of({ _tag: 'Unsupported' }, file.name)),
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { probe };
