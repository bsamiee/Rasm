import { Array, Duration, Equivalence, Schema } from 'effect';
import { Metadata } from '#/asset/metadata';
import { Placeholder } from '#/asset/placeholder';
import { Rendition } from '#/asset/rendition';

// --- [MODELS] --------------------------------------------------------------------------

const media = <const K extends string>(kind: K) => ({ kind: Schema.tag(kind), mime: Schema.TemplateLiteral([kind, '/', Schema.String]) });
const extent = Schema.Int.check(Schema.isGreaterThan(0));
const framed = { width: extent, height: extent };
const dynamicRange = Schema.TaggedUnion({ Standard: {}, High: { transfer: Schema.Literals(['pq', 'hlg']) } });
const pictured = { placeholder: Schema.optionalKey(Placeholder), color: Schema.optionalKey(Schema.NonEmptyString) };
const described = { metadata: Schema.optionalKey(Metadata) };
const timed = {
    duration: Schema.DurationFromMillis.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true })),
    codecs: Schema.Array(Schema.NonEmptyString),
};
const renditions = Schema.Array(Rendition).check(Schema.makeFilter((items) => Array.dedupeWith(items, Equivalence.Struct({ mime: Equivalence.String, width: Equivalence.Number })).length === items.length, { expected: 'one rendition per format and width' }));

const MediaAsset = Schema.Union([
    Schema.Struct({ ...media('image'), ...framed, dynamicRange: Schema.optionalKey(dynamicRange), ...pictured, ...described, renditions }),
    Schema.Struct({ ...media('video'), ...framed, dynamicRange, ...timed, ...pictured, ...described, poster: renditions }),
    Schema.Struct({ ...media('audio'), ...timed, ...described, peaks: Schema.Uint8ArrayFromBase64 }),
    Schema.Struct({ ...media('model'), ...pictured, poster: renditions }),
]).pipe(Schema.toTaggedUnion('kind'));

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaAsset };
