import { DualSchemaIdDeserializer, HeaderSchemaIdSerializer, PrefixSchemaIdSerializer, SchemaId, SerdeType } from '@confluentinc/schemaregistry';
import { WireFormat } from '#/wire-format';

// --- [VALUES] --------------------------------------------------------------------------

const serializers = { payload: PrefixSchemaIdSerializer, header: HeaderSchemaIdSerializer };

// --- [TYPES] ---------------------------------------------------------------------------

class ConfluentWireFormat extends WireFormat {
    constructor(placement: keyof typeof serializers = 'payload') {
        super({
            write: (payload, { id, guid, messageIndexes }, { serdeType, schemaType }) => {
                const headers: Record<string, unknown> = {};
                return { payload: serializers[placement]('', SerdeType[serdeType], payload, new SchemaId(schemaType, id, guid, messageIndexes), headers), headers };
            },
            read: (message, { serdeType, schemaType, headers }) => {
                const identity = new SchemaId(schemaType);
                return { identity, offset: DualSchemaIdDeserializer('', SerdeType[serdeType], message, identity, headers) };
            },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConfluentWireFormat };
