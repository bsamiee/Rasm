import { Effect, Option, Predicate, Schema, type Scope, Struct } from 'effect';
import type { Rpc, RpcGroup } from 'effect/rpc';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import { DecodedImage } from '#/ingest/decoded-image';
import type { IngestRpcs } from '#/ingest/rpcs';
import { typedFile } from '#/ingest/typed-file';

// --- [TYPES] ---------------------------------------------------------------------------

const { image, video, audio, model } = MediaAsset.cases;
const { High, Standard } = video.fields.dynamicRange.cases;
const mediaType = <K extends string, M extends Schema.Constraint>({ kind, mime }: { readonly kind: Schema.tag<K>; readonly mime: M }) => Schema.Struct({ kind: Schema.tagDefaultOmit(kind.schema.literal), mime });
const Input = Schema.Union([mediaType(image.fields), mediaType(video.fields), mediaType(audio.fields), mediaType(model.fields)]).pipe(Schema.toTaggedUnion('kind'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const classify = Schema.decodeUnknownEffect(Input);
const isHighTransfer = Schema.is(High.fields.transfer);

const loadTimedMedia = Effect.tryPromise({ try: () => import('#/ingest/timed-media'), catch: WebMediaError.from({ _tag: 'Unavailable' }, 'mediabunny') });

const readDynamicRange = ({ transfer }: VideoColorSpaceInit) => (isHighTransfer(transfer) ? High.make({ transfer }) : Standard.make({}));

const decodeColorSpace = Effect.fnUntraced(function* (file: File, type: string) {
    const decoder = yield* Effect.acquireRelease(
        Effect.sync(() => new ImageDecoder({ data: file.stream(), type, desiredWidth: 1, desiredHeight: 1 })),
        (imageDecoder) => Effect.sync(() => imageDecoder.close()),
    );
    const [frame] = yield* Effect.tryPromise({ try: () => Promise.all([decoder.decode(), decoder.tracks.ready, decoder.completed]), catch: WebMediaError.from({ _tag: 'Unreadable' }, file.name) });
    const { colorSpace } = frame.image;
    frame.image.close();
    return colorSpace;
}, Effect.scoped);

const ingestFile = Effect.fn('ingestFile')(function* (source: File, { ladder, concurrency, peakCount = 1000, poster = 0.5 }: Omit<Rpc.Payload<Rpc.ExtractTag<RpcGroup.Rpcs<typeof IngestRpcs>, 'ingest'>>, 'file' | 'metadata'>) {
    const file = typedFile(source);
    const media = yield* Effect.mapError(classify({ mime: file.type }), WebMediaError.from({ _tag: 'Unsupported' }, file.name));
    const selectPoster = (extract: (fraction: number) => Effect.Effect<Option.Option<DecodedImage>, WebMediaError, Scope.Scope>) => (Predicate.isNumber(poster) ? extract(poster) : Effect.asSome(DecodedImage.decode(poster, file.name)));
    const { fields, still } = yield* Input.match(media, {
        image: Effect.fnUntraced(function* (input: typeof Input.cases.image.Type) {
            const isDecodable = Predicate.hasProperty(globalThis, 'ImageDecoder') && (yield* Effect.promise(() => ImageDecoder.isTypeSupported(input.mime)));
            const { decoded, colorSpace } = yield* Effect.all({ decoded: DecodedImage.decode(file, file.name), colorSpace: isDecodable ? decodeColorSpace(file, input.mime) : Effect.undefined }, { concurrency: 'unbounded' });
            const { width, height } = decoded.bitmap;
            return { fields: { ...input, width, height, ...(colorSpace !== undefined && { dynamicRange: readDynamicRange(colorSpace) }) }, still: Effect.succeedSome(decoded) };
        }),
        video: Effect.fnUntraced(function* (input: typeof Input.cases.video.Type) {
            const { timedMedia } = yield* loadTimedMedia;
            const track = yield* timedMedia.video(file);
            return { fields: { ...input, ...track.fields, dynamicRange: readDynamicRange(track.colorSpace) }, still: selectPoster(track.still) };
        }),
        audio: Effect.fnUntraced(function* (input: typeof Input.cases.audio.Type) {
            const { timedMedia } = yield* loadTimedMedia;
            const track = yield* timedMedia.audio(file, { peakCount });
            return { fields: { ...input, ...track.fields }, still: selectPoster(track.still) };
        }),
        model: (input) => Effect.succeed({ fields: input, still: selectPoster(() => Effect.succeedNone) }),
    });
    const isImage = fields.kind === 'image';
    const original = isImage ? file : undefined;
    const copies = yield* Effect.transposeOption(Option.map(yield* still, (decoded) => Effect.all({ placeholder: decoded.placeholder, encoded: decoded.renditions(ladder, { original, concurrency }) })));
    const { encoded, ...preview } = Option.getOrElse(copies, () => ({ encoded: [] }));
    const renditions = encoded.map(Struct.get('rendition'));
    const asset = yield* Effect.mapError(MediaAsset.makeEffect(isImage ? { ...fields, ...preview, renditions } : { ...fields, ...preview, poster: renditions }), WebMediaError.from({ _tag: 'Unreadable' }, file.name));
    return { asset, encoded, file };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ingestFile };
