import { MediaAsset } from '@rasm/web-media/asset';
import { WebMediaError } from '@rasm/web-media/errors';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Ladder } from '@rasm/web-media/ladder';
import { Array, ByteSize, Effect, Schema, Struct } from 'effect';
import { Asset } from '#/model/asset';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPdf = Schema.is(Asset.cases.pdf.fields.mime);
const decodeAsset = Schema.decodeUnknownEffect(Asset);
const encodeMedia = Schema.encodeEffect(MediaAsset);

const inspectFile = Effect.fn('inspectFile')(function* (file: File, id: string) {
    const { mime } = Asset.cases.image.fields.renditions.schema.value.fields;
    const { asset, encoded, original } = yield* isPdf(file.type)
        ? Effect.tryPromise({ try: () => import('@rasm/web-media/view/pdf/pdfjs'), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) }).pipe(
              Effect.flatMap(({ Pdfjs }) => Pdfjs.readPages(file, { concurrency: 8 })),
              Effect.map((pages) => ({ asset: { kind: 'pdf', mime: file.type, pages }, encoded: [], original: file })),
          )
        : IngestWorker.use(({ ingest }) => ingest(file, { ladder: Ladder.make({ widths: { _tag: 'Bytes', minimumWidth: 256, minimumStep: ByteSize.kilobytes(20), maximumCount: 5 }, formats: [{ mime: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) }] }), concurrency: 8 })).pipe(
              Effect.filterOrFail(
                  (ingested) => !MediaAsset.guards.video(ingested.asset) || document.createElement('video').canPlayType(ingested.asset.type) !== '',
                  () => WebMediaError.of({ _tag: 'Unreadable' }, file.name),
              ),
              Effect.flatMap((ingested) => Effect.map(encodeMedia(ingested.asset), (media) => ({ encoded: ingested.encoded, asset: media.kind === 'image' ? Struct.omit(media, ['renditions']) : media, original: ingested.file }))),
          );
    return {
        files: new Map<number | undefined, Blob>([...encoded.map(({ rendition, blob }) => [rendition.width, blob] as const), [undefined, original]]),
        asset: yield* decodeAsset({ ...asset, id, name: file.name, size: original.size, ...(Array.isReadonlyArrayNonEmpty(encoded) && { renditions: encoded.map(({ rendition, blob }) => ({ width: rendition.width, size: blob.size, mime: rendition.mime })) }) }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectFile };
