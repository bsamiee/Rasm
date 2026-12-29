import { Array, Schema } from 'effect';
import { Transferable } from 'effect/workers';
import { MediaAsset } from '#/asset';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

const { width } = Rendition.fields;

class MediaConversion extends Schema.Class<MediaConversion, { readonly brand: unique symbol }>('MediaConversion')({
    target: Schema.TaggedUnion({
        File: { mime: Schema.Literals(['video/mp4', 'video/webm', 'video/quicktime', 'audio/aac', 'audio/flac', 'audio/mpeg', 'audio/ogg', 'audio/wav']), width: Schema.optionalKey(width) },
        Hls: { widths: Schema.NonEmptyArray(width), segmentDuration: Schema.optionalKey(Schema.DurationFromMillis) },
    }),
    quality: Schema.optionalKey(Rendition.Fraction),
    frameRate: MediaAsset.cases.video.fields.frameRate,
    muted: Schema.optionalKey(Schema.Boolean),
    metadata: Schema.optionalKey(Schema.Literals(['strip', 'keep'])),
    trim: Schema.optionalKey(Schema.Struct({ start: Schema.optionalKey(Schema.DurationFromMillis), end: Schema.optionalKey(Schema.DurationFromMillis) })),
}) {
    static readonly Event = Schema.TaggedUnion({ Progressed: { progress: Schema.Finite }, Written: { file: Schema.File.pipe(Transferable.schema(Array.empty)), isRoot: Schema.Boolean } });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaConversion };
