import { MediaAsset } from '@rasm/web-media/asset';
import { MediaError } from '@rasm/web-media/errors';
import { MetadataEngine } from '@rasm/web-media/ingest/file-metadata';
import { IngestWorker, ingestWorkerLayer } from '@rasm/web-media/ingest/worker';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, ByteSize, Effect, Function, Schema, Struct } from 'effect';
import { Asset } from '#/model/asset';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPdf = Schema.is(Asset.Stored.cases.pdf.fields.mime);
const decodeAsset = Schema.decodeUnknownEffect(Asset.Stored);

const inspectFile = Effect.fn('inspectFile')(function* (file: File, id: string) {
    const { mime } = Asset.Stored.cases.image.fields.renditions.schema.value.fields;
    const { asset, encoded, original } = yield* isPdf(file.type)
        ? Effect.tryPromise({ try: () => import('@rasm/pdf/viewer/pdfjs'), catch: MediaError.from({ _tag: 'Unavailable' }, file.name) }).pipe(
              Effect.flatMap(({ Pdfjs }) => Pdfjs.pages(file, { concurrency: 8 })),
              Effect.map((pages) => ({ asset: { kind: 'pdf', mime: file.type, pages }, encoded: [], original: file })),
          )
        : MetadataEngine.use((engine) => engine.strip(file)).pipe(
              Effect.catchReason('MediaError', 'Unsupported', () => Effect.succeed(file)),
              Effect.flatMap((stripped) =>
                  IngestWorker.use((ingest) =>
                      ingest.probe(stripped, { ladder: Rendition.Ladder.make({ widths: { _tag: 'Bytes', minimum: 256, step: ByteSize.kilobytes(20), limit: 5 }, formats: [{ mime: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) }] }), concurrency: 8, buckets: 1800 }),
                  ).pipe(
                      Effect.map((probed) => ({ ...probed, asset: MediaAsset.matchOrElse(probed.asset, { image: (image) => Struct.omit(image, ['renditions']) }, Function.identity), original: stripped })),
                      Effect.provide(ingestWorkerLayer),
                  ),
              ),
          );
    return {
        original,
        asset: yield* decodeAsset({
            ...asset,
            id,
            name: file.name,
            size: original.size,
            ...(Array.isReadonlyArrayNonEmpty(encoded) && { renditions: encoded.map(({ rendition, blob }) => ({ width: rendition.width, size: blob.size, mime: rendition.mime })) }),
        }),
        renditions: encoded.map(({ blob }) => blob),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectFile };
