import { Array, Duration, Equivalence, Schema } from 'effect';
import { WebMediaMetadata } from '#/metadata';
import { Placeholder } from '#/placeholder';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

const media = <const K extends string>(kind: K) => ({ kind: Schema.tag(kind), mime: Schema.TemplateLiteral([kind, '/', Schema.String]) });
const extent = Schema.Int.check(Schema.isGreaterThan(0));
const framed = { width: extent, height: extent };
const dynamicRange = Schema.TaggedUnion({ Standard: {}, High: { transfer: Schema.Literals(['pq', 'hlg']) } });
const pictured = { placeholder: Schema.optionalKey(Placeholder), color: Schema.optionalKey(Schema.NonEmptyString) };
const described = { metadata: Schema.optionalKey(WebMediaMetadata) };
const timed = { duration: Schema.DurationFromMillis.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true })), type: Schema.NonEmptyString };
const renditions = Schema.Array(Rendition).check(Schema.makeFilter((items) => Array.dedupeWith(items, Equivalence.Struct({ mime: Equivalence.String, width: Equivalence.Number })).length === items.length, { expected: 'one rendition per format and width' }));

const MediaAsset = Schema.Union([
    Schema.Struct({ ...media('image'), ...framed, dynamicRange: Schema.optionalKey(dynamicRange), ...pictured, ...described, renditions }),
    Schema.Struct({ ...media('video'), ...framed, dynamicRange, frameRate: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))), hasAudio: Schema.Boolean, ...timed, ...pictured, ...described, poster: renditions }),
    Schema.Struct({ ...media('audio'), ...timed, ...pictured, ...described, peaks: Schema.Uint8ArrayFromBase64, poster: renditions }),
    Schema.Struct({ ...media('model'), ...pictured, ...described, poster: renditions }),
]).pipe(Schema.toTaggedUnion('kind'));

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaAsset };
