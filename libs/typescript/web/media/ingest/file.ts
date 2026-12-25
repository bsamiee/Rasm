import { Effect, Match, Option, Predicate, Schema, Struct, type Types } from 'effect';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import { DecodedImage } from '#/ingest/decoded-image';
import type { Ladder } from '#/ladder';

// --- [TYPES] ---------------------------------------------------------------------------

const { High, Standard } = MediaAsset.cases.video.fields.dynamicRange.cases;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHighTransfer = Schema.is(High.fields.transfer);
const isKind = { image: Schema.is(MediaAsset.cases.image.fields.mime), video: Schema.is(MediaAsset.cases.video.fields.mime), audio: Schema.is(MediaAsset.cases.audio.fields.mime), model: Schema.is(MediaAsset.cases.model.fields.mime) };
const readDynamicRange = ({ transfer }: VideoColorSpaceInit) => (isHighTransfer(transfer) ? High.make({ transfer }) : Standard.make({}));

const decodeColorSpace = Effect.fnUntraced(function* (file: File, type: string) {
    const decoder = yield* Effect.acquireRelease(
        Effect.sync(() => new ImageDecoder({ data: file.stream(), type, desiredWidth: 1, desiredHeight: 1 })),
        (imageDecoder) => Effect.sync(() => imageDecoder.close()),
    );
    const [{ image }] = yield* Effect.tryPromise({ try: () => Promise.all([decoder.decode(), decoder.tracks.ready, decoder.completed]), catch: WebMediaError.from({ _tag: 'Unreadable' }, file.name) });
    const { colorSpace } = image;
    image.close();
    return colorSpace;
}, Effect.scoped);

const ingestFile = Effect.fn('ingestFile')(function* (source: File, { ladder, concurrency = 1, peakCount = 1000, poster = 0.5 }: { readonly ladder: Ladder; readonly concurrency?: Types.Concurrency | undefined; readonly peakCount?: number | undefined; readonly poster?: Blob | number | undefined }) {
    const file =
        source.type === ''
            ? yield* Effect.tryPromise({ try: () => import('effect/http'), catch: WebMediaError.from({ _tag: 'Unavailable' }, 'effect/http') }).pipe(
                  Effect.map(({ Mime }) => Option.getOrElse(Mime.getType(source.name), () => '')),
                  Effect.map((type) => new File([source], source.name, { type, lastModified: source.lastModified })),
              )
            : source;
    const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
    const loadTimedMedia = Effect.tryPromise({ try: () => import('#/ingest/timed-media'), catch: WebMediaError.from({ _tag: 'Unavailable' }, 'mediabunny') });
    const encodeRenditions = (image: DecodedImage, original?: File) => Effect.all({ placeholder: image.placeholder, encoded: image.renditions(ladder, { original, concurrency }) });
    const encodePoster = Effect.fnUntraced(function* (still: Option.Option<DecodedImage>) {
        const posterImage = Predicate.isNumber(poster) ? still : Option.some(yield* DecodedImage.decode(poster, file.name));
        const posterFiles = yield* Effect.transposeOption(Option.map(posterImage, (image) => encodeRenditions(image)));
        const encoded = Option.match(posterFiles, { onNone: () => [], onSome: Struct.get('encoded') });
        return { encoded, pictures: { ...Option.match(posterFiles, { onNone: () => ({}), onSome: Struct.pick(['placeholder']) }), poster: encoded.map(Struct.get('rendition')) } };
    });
    const ingestion = yield* Match.value(file.type).pipe(
        Match.when(
            isKind.image,
            Effect.fnUntraced(function* (type: typeof MediaAsset.cases.image.fields.mime.Type) {
                const isDecodable = yield* Predicate.hasProperty(globalThis, 'ImageDecoder') ? Effect.promise(() => ImageDecoder.isTypeSupported(type)) : Effect.succeed(false);
                const { image, colorSpace } = yield* Effect.all({ image: DecodedImage.decode(file, file.name), colorSpace: isDecodable ? decodeColorSpace(file, type) : Effect.undefined }, { concurrency: 'unbounded' });
                const { placeholder, encoded } = yield* encodeRenditions(image, file);
                const { width, height } = image.bitmap;
                return { asset: yield* Effect.mapError(MediaAsset.cases.image.makeEffect({ mime: type, width, height, ...(colorSpace !== undefined && { dynamicRange: readDynamicRange(colorSpace) }), placeholder, renditions: encoded.map(Struct.get('rendition')) }), unreadable), encoded };
            }),
        ),
        Match.when(
            isKind.video,
            Effect.fnUntraced(function* (type: typeof MediaAsset.cases.video.fields.mime.Type) {
                const { timedMedia } = yield* loadTimedMedia;
                const { fields, colorSpace, still } = yield* timedMedia.video(file, { poster: Option.liftPredicate(poster, Predicate.isNumber) });
                const { pictures, encoded } = yield* encodePoster(still);
                return { asset: yield* Effect.mapError(MediaAsset.cases.video.makeEffect({ mime: type, ...fields, dynamicRange: readDynamicRange(colorSpace), ...pictures }), unreadable), encoded };
            }),
        ),
        Match.when(
            isKind.audio,
            Effect.fnUntraced(function* (type: typeof MediaAsset.cases.audio.fields.mime.Type) {
                const { timedMedia } = yield* loadTimedMedia;
                const { fields, still } = yield* timedMedia.audio(file, { peakCount });
                const { pictures, encoded } = yield* encodePoster(still);
                return { asset: yield* Effect.mapError(MediaAsset.cases.audio.makeEffect({ mime: type, ...fields, ...pictures }), unreadable), encoded };
            }),
        ),
        Match.when(
            isKind.model,
            Effect.fnUntraced(function* (type: typeof MediaAsset.cases.model.fields.mime.Type) {
                const { pictures, encoded } = yield* encodePoster(Option.none());
                return { asset: MediaAsset.cases.model.make({ mime: type, ...pictures }), encoded };
            }),
        ),
        Match.orElse(() => WebMediaError.of({ _tag: 'Unsupported' }, file.name)),
    );
    return { ...ingestion, file };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ingestFile };
