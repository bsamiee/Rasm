import { Array, ByteSize, Duration, Effect, Function, Match, Option, Predicate, Result, Schema, Stream, type Types } from 'effect';
import { ALL_FORMATS, BlobSource, Input, type InputTrack } from 'mediabunny';
import { MediaAsset } from '#/asset';
import { Rendition } from '#/asset/rendition';
import { MediaError } from '#/errors';
import { Encoder } from '#/ingest/encoder';
import { encodePlaceholder } from '#/ingest/placeholder';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { High, Standard } = MediaAsset.cases.video.fields.dynamicRange.cases;
const ranged = ({ transfer }: VideoColorSpaceInit) =>
    Match.value(transfer).pipe(
        Match.when(Schema.is(High.fields.transfer), (signal) => High.make({ transfer: signal })),
        Match.orElse(() => Standard.make({})),
    );

const probe = Effect.fn('probe')(function* (file: File, { ladder, concurrency }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency }) {
    const unreadable = MediaError.of({ _tag: 'Unreadable' }, file.name);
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
        return { track, ...fields };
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
                const scale = Math.min(1, 100 / Math.max(source.width, source.height));
                const sample = new OffscreenCanvas(Math.max(1, Math.round(source.width * scale)), Math.max(1, Math.round(source.height * scale)));
                const context = yield* Effect.mapError(Effect.fromNullishOr(sample.getContext('2d', { colorSpace: 'display-p3' })), MediaError.of({ _tag: 'Unsupported' }, file.name));
                context.imageSmoothingQuality = 'high';
                context.drawImage(source, 0, 0, sample.width, sample.height);
                const placeholder = yield* Effect.fromResult(encodePlaceholder(context.getImageData(0, 0, sample.width, sample.height)));
                const original: readonly Pick<Rendition, 'width' | 'size'>[] = [{ width: source.width, size: ByteSize.bytes(file.size) }];
                const ladders = yield* Effect.forEach(
                    ladder.formats,
                    (format) =>
                        Stream.runCollect(
                            Stream.unfold(format.mime === mime ? original : [], (rungs) =>
                                Option.match(Rendition.next(ladder, source.width, rungs), {
                                    onNone: () => Effect.undefined,
                                    onSome: (width) => Effect.map(Encoder.encode(source, { ...format, width, subject: file.name }), (encoded) => [encoded, [...rungs, encoded.rendition]] as const),
                                }),
                            ),
                        ),
                    { concurrency },
                );
                const kept = Array.flatten(ladders).filter(({ blob }) => blob.size < file.size);
                return {
                    asset: MediaAsset.cases.image.make({
                        mime,
                        width: source.width,
                        height: source.height,
                        ...dynamicRange.pipe(
                            Option.map((range) => ({ dynamicRange: range })),
                            Option.getOrUndefined,
                        ),
                        placeholder,
                        renditions: kept.map(({ rendition }) => rendition),
                    }),
                    encoded: kept,
                };
            }),
        ),
        Match.when(Schema.is(MediaAsset.cases.video.fields.mime), (mime) =>
            Effect.gen(function* () {
                const { track, ...fields } = yield* timed((input) => input.getPrimaryVideoTrack());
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
                return { asset: yield* Effect.mapError(MediaAsset.cases.video.makeEffect({ mime, ...framed, ...fields, poster: [] }), unreadable), encoded: [] };
            }),
        ),
        Match.when(Schema.is(MediaAsset.cases.audio.fields.mime), (mime) =>
            Effect.gen(function* () {
                const { track: _, ...fields } = yield* timed((input) => input.getPrimaryAudioTrack());
                return { asset: yield* Effect.mapError(MediaAsset.cases.audio.makeEffect({ mime, ...fields, peaks: new Uint8Array() }), unreadable), encoded: [] };
            }),
        ),
        Match.orElse(() => MediaError.of({ _tag: 'Unsupported' }, file.name)()),
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { probe };
