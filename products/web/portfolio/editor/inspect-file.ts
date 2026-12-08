import { MediaAsset } from '@rasm/media/asset';
import { MediaError } from '@rasm/media/errors';
import { writeMetadata } from '@uswriting/exiftool';
import { Array, Effect, Predicate, Schema, Semaphore, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { Asset, ImageAsset, Rendition } from '#/model/asset';

// --- [CONSTANTS] -----------------------------------------------------------------------

const exiftool = Semaphore.makeUnsafe(1);

// --- [MODELS] --------------------------------------------------------------------------

const scaling = MediaAsset.Scaling.make({ minimumWidth: 256, ratio: 2 });
const rewritable = Schema.Literals([...ImageAsset.fields.mime.literals, 'video/mp4']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const inspectFile = Effect.fn('inspectFile')(function* (file: File, id: string) {
    const { mime } = Rendition.fields;
    const services = yield* Effect.context<HttpClient.HttpClient>();
    const stripped = Schema.is(rewritable)(file.type)
        ? yield* Effect.tryPromise({
              try: () =>
                  writeMetadata(
                      file,
                      { 'Location:all': '', '*Serial*': '', 'MakerNotes:all': '' },
                      { args: ['-m', '-q', '-q'], fetch: () => Effect.runPromiseWith(services)(HttpClient.get(`${import.meta.env.BASE_URL}exiftool/dist/esm/zeroperl.wasm`).pipe(Effect.flatMap((response) => response.pipe(HttpClientResponse.toWeb, Effect.fromOption)))) },
                  ),
              catch: MediaError.of({ _tag: 'Unreadable' }, file.name),
          }).pipe(
              Effect.flatMap((result) => (result.success ? Effect.succeed(new File([result.data], file.name, { type: file.type, lastModified: file.lastModified })) : MediaError.of({ _tag: 'Unreadable' }, file.name)(result.error))),
              exiftool.withPermits(1),
          )
        : file;
    const inspection = yield* MediaAsset(stripped, { scaling, concurrency: 8, type: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) });
    const { _tag, renditions, ...measured } = Predicate.isTagged(inspection, 'Image') ? inspection : { ...inspection, renditions: [] };
    return {
        original: stripped,
        asset: yield* Schema.decodeUnknownEffect(Asset)({
            ...measured,
            kind: String.uncapitalize(_tag),
            id,
            name: file.name,
            size: stripped.size,
            mime: file.type,
            ...(Array.isReadonlyArrayNonEmpty(renditions) && { renditions: renditions.map((rendition) => ({ width: rendition.width, size: rendition.file.size, mime: rendition.file.type })) }),
        }),
        renditions: Array.map(renditions, Struct.get('file')),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectFile };
