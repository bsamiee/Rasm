import { Array, Duration, Effect, Equivalence, Option, Schema, Struct, UndefinedOr } from 'effect';
import { WebMediaError } from '#/errors';
import { WebMediaMetadata } from '#/metadata';
import { Placeholder } from '#/placeholder';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

const preview = { placeholder: Schema.optionalKey(Placeholder), color: Schema.optionalKey(Schema.NonEmptyString) };
const kindFields = <const K extends string>(kind: K) => ({ kind: Schema.tag(kind), mime: Schema.TemplateLiteral([kind, '/', Schema.String]), ...preview, metadata: Schema.optionalKey(WebMediaMetadata) });
const sizeFields = Struct.pick(Rendition.fields, ['width', 'height']);
const durationFields = { duration: Schema.DurationFromMillis.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true })), type: Schema.NonEmptyString };
const dynamicRange = Schema.TaggedUnion({ Standard: {}, High: { transfer: Schema.Literals(['pq', 'hlg']) } });
const renditions = Schema.Array(Rendition).check(Schema.makeFilter((items) => Array.dedupeWith(items, Equivalence.Struct({ mime: Equivalence.String, width: Equivalence.Number })).length === items.length, { expected: 'one rendition per format and width' }));

const MediaAsset = Schema.Union([
    Schema.Struct({ ...kindFields('image'), ...sizeFields, dynamicRange: Schema.optionalKey(dynamicRange), renditions }),
    Schema.Struct({ ...kindFields('video'), ...sizeFields, ...durationFields, dynamicRange, frameRate: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))), hasAudio: Schema.optionalKey(Schema.Boolean), poster: renditions }),
    Schema.Struct({ ...kindFields('audio'), ...durationFields, peaks: Schema.Uint8ArrayFromBase64, poster: Schema.optionalKey(renditions) }),
    Schema.Struct({ ...kindFields('model'), poster: renditions }),
]).pipe(Schema.toTaggedUnion('kind'), (schema) =>
    Object.assign(schema, {
        resolveFile: (source: File) =>
            source.type === ''
                ? Effect.tryPromise({ try: () => import('effect/http'), catch: WebMediaError.from({ _tag: 'Unavailable' }, 'effect/http') }).pipe(
                      Effect.map(({ Mime }) => Option.match(Mime.getType(source.name), { onNone: () => source, onSome: (type) => new File([source], source.name, { type, lastModified: source.lastModified }) })),
                  )
                : Effect.succeed(source),
        maximumPeak: 2 ** (8 * Uint8Array.BYTES_PER_ELEMENT) - 1,
        placeholderStyle: (asset?: Schema.Struct.Type<typeof preview>) => ({ '--media-color': asset?.color, '--media-placeholder': UndefinedOr.map(asset?.placeholder, (placeholder) => `url("${placeholder.dataUrl()}")`) }),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaAsset };
