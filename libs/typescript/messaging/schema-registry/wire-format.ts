import { Buffer } from 'node:buffer';
import { AVRO_TYPE, type DeserializerConfig, SerdeType, type SerializerConfig } from '@confluentinc/schemaregistry';
import { Data, Predicate, Result, Schema, Struct } from 'effect';
import { SchemaRegistryError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly serdeType: keyof typeof SerdeType;
    readonly schemaType: string;
    readonly headers: Readonly<Record<string, unknown>>;
}

interface Envelope extends Options {
    readonly topic: string;
}

const Identity = Schema.Struct({ ...Struct.Record(['id', 'contentId', 'globalId'], Schema.optional(Schema.Natural)), guid: Schema.optional(Schema.String.check(Schema.isGUID())), messageIndexes: Schema.Natural.pipe(Schema.Array, Schema.mutable, Schema.optional) }).check(
    Schema.makeFilter(({ messageIndexes: _, ...ids }) => Object.values(ids).some(Predicate.isNotUndefined), { expected: 'schema ID or GUID' }),
);

class WireFormat extends Data.Class<{ readonly write: (payload: Buffer, identity: typeof Identity.Type, envelope: Envelope) => { readonly payload: Buffer; readonly headers?: Envelope['headers'] }; readonly read: (message: Buffer, envelope: Envelope) => { readonly identity: unknown; readonly offset: number } }> {
    readonly serde = {
        schemaIdSerializer: (topic, serdeType, payload, schemaId, headers: Record<string, unknown> = {}) => {
            const encoded = this.write(payload, identify(schemaId), { topic, serdeType, schemaType: schemaId.schemaType, headers });
            Object.defineProperties(headers, Object.getOwnPropertyDescriptors({ ...encoded.headers }));
            return encoded.payload;
        },
        schemaIdDeserializer: (topic, serdeType, message, schemaId, headers: Options['headers'] = {}) => {
            const { identity, offset } = this.read(message, { topic, serdeType, schemaType: schemaId.schemaType, headers });
            Object.assign(schemaId, identify(identity));
            return offset;
        },
    } satisfies SerializerConfig & DeserializerConfig;

    encode(topic: string, payload: Uint8Array, identity: typeof Identity.Type, options: Partial<Options> = {}) {
        return frame(topic, payload, options, (bytes, envelope) => {
            const encoded = this.write(bytes, identify(identity), envelope);
            return { payload: encoded.payload, headers: { ...envelope.headers, ...encoded.headers } };
        });
    }

    decode(topic: string, payload: Uint8Array, options: Partial<Options> = {}) {
        return frame(topic, payload, options, (message, envelope) => {
            const { identity, offset } = this.read(message, envelope);
            return { ...identify(identity), payload: message.subarray(offset) };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const frame = <A>(topic: string, { buffer, byteOffset, byteLength }: Uint8Array, { serdeType = SerdeType.VALUE, schemaType = AVRO_TYPE, headers = {} }: Partial<Options>, run: (bytes: Buffer, envelope: Envelope) => A) =>
    Result.try({ try: () => run(Buffer.from(buffer, byteOffset, byteLength), { topic, serdeType, schemaType, headers }), catch: SchemaRegistryError.from({ _tag: 'Serialization' }, topic) });

const identify = Schema.decodeUnknownSync(Identity);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WireFormat };
