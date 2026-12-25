import { Buffer } from 'node:buffer';
import { Data, Result, Schema } from 'effect';
import { SchemaRegistryError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

const Identity = Schema.Struct({ id: Schema.optional(Schema.Natural), guid: Schema.optional(Schema.String.check(Schema.isGUID())), messageIndexes: Schema.Natural.pipe(Schema.Array, Schema.mutable, Schema.optional) }).check(
    Schema.makeFilter(({ id, guid }) => id !== undefined || guid !== undefined, { expected: 'schema ID or GUID' }),
);

interface Envelope {
    readonly serdeType: 'KEY' | 'VALUE';
    readonly schemaType: string;
    readonly headers: Readonly<Record<string, unknown>>;
}

class WireFormat extends Data.Class<{ readonly write: (payload: Buffer, identity: typeof Identity.Type, envelope: Envelope) => { readonly payload: Buffer; readonly headers?: Envelope['headers'] }; readonly read: (framed: Buffer, envelope: Envelope) => { readonly identity: unknown; readonly offset: number } }> {
    encode(topic: string, payload: Uint8Array, identity: typeof Identity.Type, { serdeType = 'VALUE', schemaType = 'AVRO', headers = {} }: Partial<Envelope> = {}) {
        return Result.try({
            try: () => {
                const written = this.write(toBuffer(payload), identify(identity), { serdeType, schemaType, headers });
                return { payload: written.payload, headers: { ...headers, ...written.headers } };
            },
            catch: SchemaRegistryError.from({ _tag: 'Serialization' }, topic),
        });
    }

    decode(topic: string, payload: Uint8Array, { serdeType = 'VALUE', schemaType = 'AVRO', headers = {} }: Partial<Envelope> = {}) {
        return Result.try({
            try: () => {
                const framed = toBuffer(payload);
                const { identity, offset } = this.read(framed, { serdeType, schemaType, headers });
                return { ...identify(identity), payload: framed.subarray(offset) };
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
