import { Array, Duration, Equivalence, Schema, Struct } from 'effect';
import { WebMediaMetadata } from '#/metadata';
import { Placeholder } from '#/placeholder';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

const kindFields = <const K extends string>(kind: K) => ({ kind: Schema.tag(kind), mime: Schema.TemplateLiteral([kind, '/', Schema.String]), placeholder: Schema.optionalKey(Placeholder), color: Schema.optionalKey(Schema.NonEmptyString), metadata: Schema.optionalKey(WebMediaMetadata) });
const sizeFields = Struct.pick(Rendition.fields, ['width', 'height']);
const durationFields = { duration: Schema.DurationFromMillis.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true })), type: Schema.NonEmptyString };
const dynamicRange = Schema.TaggedUnion({ Standard: {}, High: { transfer: Schema.Literals(['pq', 'hlg']) } });
const renditions = Schema.Array(Rendition).check(Schema.makeFilter((items) => Array.dedupeWith(items, Equivalence.Struct({ mime: Equivalence.String, width: Equivalence.Number })).length === items.length, { expected: 'one rendition per format and width' }));

const MediaAsset = Schema.Union([
    Schema.Struct({ ...kindFields('image'), ...sizeFields, dynamicRange: Schema.optionalKey(dynamicRange), renditions }),
    Schema.Struct({ ...kindFields('video'), ...sizeFields, ...durationFields, dynamicRange, frameRate: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))), hasAudio: Schema.optionalKey(Schema.Boolean), poster: renditions }),
    Schema.Struct({ ...kindFields('audio'), ...durationFields, peaks: Schema.Uint8ArrayFromBase64, poster: Schema.optionalKey(renditions) }),
    Schema.Struct({ ...kindFields('model'), poster: renditions }),
]).pipe(Schema.toTaggedUnion('kind'));

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaAsset };
