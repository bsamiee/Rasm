import { MediaAsset } from '@rasm/web-media/asset';
import { MediaError } from '@rasm/web-media/errors';
import { probe } from '@rasm/web-media/probe';
import { Rendition } from '@rasm/web-media/rendition';
import { writeMetadata } from '@uswriting/exiftool';
import { Array, Effect, Function, Schema, Semaphore, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { Asset, ImageAsset, PdfAsset } from '#/model/asset';

// --- [CONSTANTS] -----------------------------------------------------------------------

const exiftool = Semaphore.makeUnsafe(1);

// --- [MODELS] --------------------------------------------------------------------------

const rewritable = Schema.Literals([...ImageAsset.fields.mime.literals, 'video/mp4']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const inspectFile = Effect.fn('inspectFile')(function* (file: File, id: string) {
    const { mime } = ImageAsset.fields.renditions.schema.value.fields;
    const services = yield* Effect.context<HttpClient.HttpClient>();
    const stripped = Schema.is(rewritable)(file.type)
        ? yield* Effect.tryPromise({
              try: () =>
                  writeMetadata(
                      file,
                      { 'Location:all': '', '*Serial*': '', 'MakerNotes:all': '' },
                      { args: ['-m', '-q', '-q'], fetch: () => Effect.runPromiseWith(services)(HttpClient.get(`${import.meta.env.BASE_URL}exiftool/zeroperl.wasm`).pipe(Effect.flatMap((response) => response.pipe(HttpClientResponse.toWeb, Effect.fromOption)))) },
                  ),
              catch: MediaError.of({ _tag: 'Unreadable' }, file.name),
          }).pipe(
              Effect.flatMap((result) => (result.success ? Effect.succeed(new File([result.data], file.name, { type: file.type, lastModified: file.lastModified })) : MediaError.of({ _tag: 'Unreadable' }, file.name)(result.error))),
              exiftool.withPermits(1),
          )
        : file;
    const { asset, encoded } = yield* Schema.is(PdfAsset.fields.mime)(file.type)
        ? Effect.tryPromise({ try: () => import('@rasm/pdf/pdfjs/viewer'), catch: MediaError.of({ _tag: 'Unavailable' }, file.name) }).pipe(
              Effect.flatMap(({ Pdf }) => Pdf.pages(stripped, { concurrency: 8 })),
              Effect.map((pages) => ({ asset: { kind: 'pdf', mime: file.type, pages }, encoded: [] })),
          )
        : probe(stripped, { ladder: Rendition.Ladder.make({ minimumWidth: 256, ratio: 2, formats: [{ mime: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) }] }), concurrency: 8 }).pipe(
              Effect.map((probed) => ({ ...probed, asset: MediaAsset.matchOrElse(probed.asset, { image: (image) => Struct.omit(image, ['renditions']) }, Function.identity) })),
          );
    return {
        original: stripped,
        asset: yield* Schema.decodeUnknownEffect(Asset)({
            ...asset,
            id,
            name: file.name,
            size: stripped.size,
            ...(Array.isReadonlyArrayNonEmpty(encoded) && { renditions: encoded.map(({ rendition, blob }) => ({ width: rendition.width, size: blob.size, mime: rendition.mime })) }),
        }),
        renditions: encoded.map(({ blob }) => blob),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectFile };
