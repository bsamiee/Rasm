import { Buffer } from 'node:buffer';
import { Data, Predicate, Result, Schema } from 'effect';
import { SchemaRegistryError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

const Id = Schema.optional(Schema.Natural);
const Identity = Schema.Struct({ id: Id, contentId: Id, globalId: Id, guid: Schema.optional(Schema.String.check(Schema.isGUID())), messageIndexes: Schema.Natural.pipe(Schema.Array, Schema.mutable, Schema.optional) }).check(
    Schema.makeFilter(({ messageIndexes: _, ...ids }) => Object.values(ids).some(Predicate.isNotUndefined), { expected: 'schema ID or GUID' }),
);

interface Envelope {
    readonly serdeType: 'KEY' | 'VALUE';
    readonly schemaType: string;
    readonly headers: Readonly<Record<string, unknown>>;
}

class WireFormat extends Data.Class<{ readonly write: (payload: Buffer, identity: typeof Identity.Type, envelope: Envelope) => { readonly payload: Buffer; readonly headers?: Envelope['headers'] }; readonly read: (message: Buffer, envelope: Envelope) => { readonly identity: unknown; readonly offset: number } }> {
    encode(topic: string, payload: Uint8Array, identity: typeof Identity.Type, { serdeType = 'VALUE', schemaType = 'AVRO', headers = {} }: Partial<Envelope> = {}) {
        return Result.try({
            try: () => {
                const encodedMessage = this.write(toBuffer(payload), identify(identity), { serdeType, schemaType, headers });
                return { payload: encodedMessage.payload, headers: { ...headers, ...encodedMessage.headers } };
            },
            catch: SchemaRegistryError.from({ _tag: 'Serialization' }, topic),
        });
    }

    decode(topic: string, payload: Uint8Array, { serdeType = 'VALUE', schemaType = 'AVRO', headers = {} }: Partial<Envelope> = {}) {
        return Result.try({
            try: () => {
                const message = toBuffer(payload);
                const { identity, offset } = this.read(message, { serdeType, schemaType, headers });
                return { ...identify(identity), payload: message.subarray(offset) };
            },
            catch: SchemaRegistryError.from({ _tag: 'Serialization' }, topic),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const identify = Schema.decodeUnknownSync(Identity);
const toBuffer = ({ buffer, byteOffset, byteLength }: Uint8Array) => Buffer.from(buffer, byteOffset, byteLength);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WireFormat };
