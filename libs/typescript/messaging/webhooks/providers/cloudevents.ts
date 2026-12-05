import { Option, Predicate, Schema, SchemaGetter, Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [MODELS] --------------------------------------------------------------------------

const optionalNull = <S extends Schema.Top>(schema: S) =>
    schema.pipe(
        Schema.NullOr,
        Schema.optionalKey,
        Schema.decodeTo(schema.pipe(Schema.toType, Schema.optionalKey), {
            decode: SchemaGetter.transformOptional(Option.filter(Predicate.isNotNull)),
            encode: SchemaGetter.passthrough(),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudEvents = Endpoint.make({
    protocol: Scheme.bearer,
    payload: Schema.Struct({
        specversion: Schema.Literal('1.0'),
        ...Struct.Record(['id', 'source', 'type'], Schema.NonEmptyString),
        ...Struct.Record(['datacontenttype', 'dataschema', 'subject'], optionalNull(Schema.NonEmptyString)),
        time: optionalNull(Schema.DateTimeUtcFromString),
        data: Schema.optionalKey(Schema.Json),
        data_base64: optionalNull(Schema.Uint8ArrayFromBase64),
    }).check(Schema.makeFilter(({ data, data_base64 }) => data === undefined || data_base64 === undefined, { expected: 'at most one of data or data_base64' })),
    contentType: 'application/cloudevents+json',
    deliveryId: Struct.get('id'),
    eventType: Struct.get('type'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvents };
