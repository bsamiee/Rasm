import { MediaAsset } from '@rasm/web-media/asset';
import { WebMediaError } from '@rasm/web-media/errors';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Ladder } from '@rasm/web-media/ladder';
import { Array, ByteSize, Effect, Function, Schema, Struct } from 'effect';
import { Asset } from '#/model/asset';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPdf = Schema.is(Asset.Stored.cases.pdf.fields.mime);
const decodeAsset = Schema.decodeUnknownEffect(Asset.Stored);

const inspectFile = Effect.fn('inspectFile')(function* (file: File, id: string) {
    const { mime } = Asset.Stored.cases.image.fields.renditions.schema.value.fields;
    const { asset, encoded, original } = yield* isPdf(file.type)
        ? Effect.tryPromise({ try: () => import('@rasm/pdf/viewer/pdfjs'), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) }).pipe(
              Effect.flatMap(({ Pdfjs }) => Pdfjs.pages(file, { concurrency: 8 })),
              Effect.map((pages) => ({ asset: { kind: 'pdf', mime: file.type, pages }, encoded: [], original: file })),
          )
        : IngestWorker.use(
              Effect.fnUntraced(function* ({ ingest, stripMetadata }) {
                  const stripped = yield* Effect.catchReason(stripMetadata(file), 'WebMediaError', 'Unsupported', () => Effect.succeed(file));
                  const ingested = yield* ingest(stripped, { ladder: Ladder.make({ widths: { _tag: 'Bytes', minimumWidth: 256, minimumStep: ByteSize.kilobytes(20), maximumCount: 5 }, formats: [{ mime: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) }] }), concurrency: 8 });
                  return { ...ingested, asset: MediaAsset.matchOrElse(ingested.asset, { image: (image) => Struct.omit(image, ['renditions']) }, Function.identity), original: stripped };
              }),
          );
    return {
        original,
        asset: yield* decodeAsset({ ...asset, id, name: file.name, size: original.size, ...(Array.isReadonlyArrayNonEmpty(encoded) && { renditions: encoded.map(({ rendition, blob }) => ({ width: rendition.width, size: blob.size, mime: rendition.mime })) }) }),
        renditions: encoded.map(({ blob }) => blob),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectFile };
