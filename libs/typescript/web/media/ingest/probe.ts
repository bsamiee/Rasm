import { Array, Duration, Effect, Function, Match, Predicate, Result, Schema, type Types } from 'effect';
import { ALL_FORMATS, BlobSource, Input, type InputTrack } from 'mediabunny';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import { Encoder } from '#/ingest/encoder';
import { encodePlaceholder } from '#/ingest/placeholder';
import { Rendition } from '#/rendition';

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                const source = yield* Encoder.decode(file, file.name);
                const scale = Math.min(1, 100 / Math.max(source.width, source.height));
                const sample = new OffscreenCanvas(Math.max(1, Math.round(source.width * scale)), Math.max(1, Math.round(source.height * scale)));
                const context = yield* Effect.mapError(Effect.fromNullishOr(sample.getContext('2d', { colorSpace: 'display-p3' })), MediaError.of({ _tag: 'Unsupported' }, file.name));
                context.imageSmoothingQuality = 'high';
                context.drawImage(source, 0, 0, sample.width, sample.height);
                const placeholder = yield* Effect.fromResult(encodePlaceholder(context.getImageData(0, 0, sample.width, sample.height)));
                const encoded = yield* Effect.forEach(
                    Array.cartesianWith(ladder.formats, Rendition.widths(ladder, source.width), (format, width) => ({ ...format, width, subject: file.name })).filter((target) => target.mime !== mime || target.width < source.width),
                    (target) => Encoder.encode(source, target),
                    { concurrency },
                );
                const kept = encoded.filter(({ blob }) => blob.size < file.size);
                return { asset: MediaAsset.cases.image.make({ mime, width: source.width, height: source.height, placeholder, renditions: kept.map(({ rendition }) => rendition) }), encoded: kept };
            }),
        ),
        Match.when(Schema.is(MediaAsset.cases.video.fields.mime), (mime) =>
            Effect.gen(function* () {
                const { track, ...fields } = yield* timed((input) => input.getPrimaryVideoTrack());
                const extent = yield* Effect.all({ width: read(() => track.getDisplayWidth()), height: read(() => track.getDisplayHeight()) }, { concurrency: 'unbounded' });
                return { asset: yield* Effect.mapError(MediaAsset.cases.video.makeEffect({ mime, ...extent, ...fields, poster: [] }), unreadable), encoded: [] };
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
