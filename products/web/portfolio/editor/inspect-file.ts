import { MediaAsset } from '@rasm/media/asset';
import { Array, Effect, Predicate, Schema, String, Struct } from 'effect';
import { Asset, Rendition } from '#/model/asset';

// --- [MODELS] --------------------------------------------------------------------------

const scaling = MediaAsset.Scaling.make({ minimumWidth: 256, ratio: 2 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const inspectFile = Effect.fn('inspectFile')(function* (file: File, id: string) {
    const { mime } = Rendition.fields;
    const inspection = yield* MediaAsset(file, { scaling, concurrency: 8, type: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) });
    const { _tag, renditions, ...measured } = Predicate.isTagged(inspection, 'Image') ? inspection : { ...inspection, renditions: [] };
    return {
        asset: yield* Schema.decodeUnknownEffect(Asset)({
            ...measured,
            kind: String.uncapitalize(_tag),
            id,
            name: file.name,
            size: file.size,
            mime: file.type,
            ...(Array.isReadonlyArrayNonEmpty(renditions) && { renditions: renditions.map((rendition) => ({ width: rendition.width, size: rendition.file.size, mime: rendition.file.type })) }),
        }),
        renditions: Array.map(renditions, Struct.get('file')),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectFile };
