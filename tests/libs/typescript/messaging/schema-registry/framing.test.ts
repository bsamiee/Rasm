import { Buffer } from 'node:buffer';
import { AVRO_TYPE, HeaderSchemaIdSerializer, PROTOBUF_TYPE, SchemaId, SerdeType } from '@confluentinc/schemaregistry';
import { assert, it } from '@effect/vitest';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import { Framing } from '@rasm/schema-registry/framing';
import { Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOPIC = 'ledger';
const PAYLOAD = Buffer.from('deadbeef', 'hex');
const GUID = '01234567-89ab-4cde-8f01-23456789abcd';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { name: 'AVRO schema ID', schemaType: 'AVRO' as const, prefix: '0001020304', indexes: undefined },
    { name: 'protobuf first message compact index', schemaType: 'PROTOBUF' as const, prefix: '000102030400', indexes: [0] },
    { name: 'protobuf nested indexes with multibyte varint', schemaType: 'PROTOBUF' as const, prefix: '000102030404028001', indexes: [1, 64] },
])('confluent V0: $name uses network-byte-order ID and signed zigzag indexes', ({ schemaType, prefix, indexes }) => {
    const expected = Buffer.from(`${prefix}deadbeef`, 'hex');
    const schemaId = new SchemaId(schemaType, 16_909_060, undefined, indexes);
    assert.deepStrictEqual(Result.getOrThrow(Framing.encodeConfluent(TOPIC, PAYLOAD, { schemaId })), { payload: expected, headers: {} });
    const decoded = Result.getOrThrow(Framing.decodeConfluent(TOPIC, expected, { schemaType }));
    assert.strictEqual(decoded.schemaId.id, 16_909_060);
    assert.deepStrictEqual(decoded.schemaId.messageIndexes, indexes);
    assert.deepStrictEqual(decoded.payload, PAYLOAD);
});

it.each([
    { serdeType: SerdeType.KEY, header: '__key_schema_id' },
    { serdeType: SerdeType.VALUE, header: '__value_schema_id' },
])('confluent V1: $serdeType GUID travels in the corresponding header, not the payload', ({ serdeType, header }) => {
    const expectedHeader = Buffer.from('010123456789ab4cde8f0123456789abcd', 'hex');
    const encoded = Result.getOrThrow(Framing.encodeConfluent(TOPIC, PAYLOAD, { serdeType, schemaId: new SchemaId(AVRO_TYPE, undefined, GUID), schemaIdSerializer: HeaderSchemaIdSerializer }));
    assert.deepStrictEqual(encoded, { payload: PAYLOAD, headers: { [header]: expectedHeader } });
    const decoded = Result.getOrThrow(Framing.decodeConfluent(TOPIC, PAYLOAD, { serdeType, headers: { [header]: [Buffer.from('00ffffffff', 'hex'), expectedHeader] } }));
    assert.strictEqual(decoded.schemaId.guid, GUID);
    assert.deepStrictEqual(decoded.payload, PAYLOAD);
});

it('confluent V1 also recognizes a prefixed GUID', () => {
    const decoded = Result.getOrThrow(Framing.decodeConfluent(TOPIC, Buffer.from('010123456789ab4cde8f0123456789abcddeadbeef', 'hex')));
    assert.strictEqual(decoded.schemaId.guid, GUID);
    assert.deepStrictEqual(decoded.payload, PAYLOAD);
});

it.each([
    { name: 'unknown magic', wire: '0201020304', schemaType: 'AVRO' as const },
    { name: 'truncated ID', wire: '00010203', schemaType: 'AVRO' as const },
    { name: 'negative ID', wire: '00ffffffff', schemaType: 'AVRO' as const },
    { name: 'negative protobuf index', wire: '00010203040201', schemaType: 'PROTOBUF' as const },
    { name: 'truncated protobuf index list', wire: '00010203040402', schemaType: 'PROTOBUF' as const },
])('confluent rejects $name as serialization failure', ({ wire, schemaType }) => {
    const failure = Framing.decodeConfluent(TOPIC, Buffer.from(wire, 'hex'), { schemaType }).pipe(Result.flip, Result.getOrThrow);
    assert.instanceOf(failure, SchemaRegistryError);
    assert.deepStrictEqual(failure.reason, { _tag: 'Serialization' });
    assert.strictEqual(failure.subject, TOPIC);
});

it.each([
    { name: 'missing ID', schemaId: new SchemaId(AVRO_TYPE) },
    { name: 'fractional ID', schemaId: new SchemaId(AVRO_TYPE, 1.5) },
    { name: 'overflowing ID', schemaId: new SchemaId(AVRO_TYPE, 2_147_483_648) },
    { name: 'malformed GUID', schemaId: new SchemaId(AVRO_TYPE, 7, 'invalid-guid') },
    { name: 'negative protobuf index', schemaId: new SchemaId(PROTOBUF_TYPE, 4, undefined, [-1]) },
])('confluent refuses to encode $name', ({ schemaId }) => {
    const failure = Framing.encodeConfluent(TOPIC, PAYLOAD, { schemaId }).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual(failure.reason, { _tag: 'Serialization' });
    assert.strictEqual(failure.subject, TOPIC);
});

it.each([
    { width: 4 as const, id: 0n, wire: '0000000000', payload: new Uint8Array() },
    { width: 4 as const, id: 2_147_483_647n, wire: '007fffffffdeadbeef', payload: new Uint8Array(PAYLOAD) },
    { width: 8 as const, id: 9_007_199_254_740_993n, wire: '000020000000000001deadbeef', payload: new Uint8Array(PAYLOAD) },
    { width: 8 as const, id: 9_223_372_036_854_775_807n, wire: '007fffffffffffffffdeadbeef', payload: new Uint8Array(PAYLOAD) },
])('apicurio preserves $id in the $width-byte signed big-endian frame', ({ width, id, wire, payload }) => {
    const expected = new Uint8Array(Buffer.from(wire, 'hex'));
    assert.deepStrictEqual(Result.getOrThrow(Framing.encodeApicurio(TOPIC, payload, { id, width })), expected);
    const padded = Buffer.from(`aabb${wire}cc`, 'hex').subarray(2, -1);
    const decoded = Result.getOrThrow(Framing.decodeApicurio(TOPIC, padded, { width }));
    assert.strictEqual(decoded.id, id);
    assert.isUndefined(decoded.idKind);
    assert.deepStrictEqual(new Uint8Array(decoded.payload), payload);
});

it.each([
    { width: 4 as const, id: -1n },
    { width: 4 as const, id: 2_147_483_648n },
    { width: 8 as const, id: 9_223_372_036_854_775_808n },
])('apicurio refuses $id outside the nonnegative signed $width-byte range', ({ width, id }) => {
    const failure = Framing.encodeApicurio(TOPIC, PAYLOAD, { id, width }).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual(failure.reason, { _tag: 'Serialization' });
    assert.strictEqual(failure.subject, TOPIC);
});

it.each([
    { name: 'binary global ID with nonzero view offset', serdeType: SerdeType.VALUE, headers: { 'apicurio.value.globalId': Buffer.from('ff00000102ee', 'hex').subarray(1, -1) }, id: 258n, idKind: 'globalId' },
    { name: 'last repeated content ID', serdeType: SerdeType.KEY, headers: { 'apicurio.key.contentId': ['1', '9007199254740993'] }, id: 9_007_199_254_740_993n, idKind: 'contentId' },
    { name: 'eight-byte global ID', serdeType: SerdeType.KEY, headers: { 'apicurio.key.globalId': Buffer.from('0020000000000001', 'hex') }, id: 9_007_199_254_740_993n, idKind: 'globalId' },
    { name: 'decimal text in a binary header', serdeType: SerdeType.VALUE, headers: { 'apicurio.value.contentId': Buffer.from('258', 'utf-8') }, id: 258n, idKind: 'contentId' },
])('apicurio header mode: $name leaves the payload intact', ({ serdeType, headers, id, idKind }) => {
    const decoded = Result.getOrThrow(Framing.decodeApicurio(TOPIC, PAYLOAD, { serdeType, headers }));
    assert.strictEqual(decoded.id, id);
    assert.strictEqual(decoded.idKind, idKind);
    assert.deepStrictEqual(new Uint8Array(decoded.payload), new Uint8Array(PAYLOAD));
});

it('apicurio ignores the opposite serde header and falls back to the payload ID', () => {
    const decoded = Result.getOrThrow(Framing.decodeApicurio(TOPIC, Buffer.from('0000000102deadbeef', 'hex'), { width: 4, headers: { 'apicurio.key.globalId': '999' } }));
    assert.strictEqual(decoded.id, 258n);
    assert.isUndefined(decoded.idKind);
    assert.deepStrictEqual(new Uint8Array(decoded.payload), new Uint8Array(PAYLOAD));
});

it.each([
    { name: 'short payload prefix', wire: '00010203', headers: {} },
    { name: 'wrong magic', wire: '0100000001', headers: {} },
    { name: 'negative binary ID', wire: '00ffffffff', headers: {} },
    { name: 'malformed header', wire: 'deadbeef', headers: { 'apicurio.value.globalId': 'garbage' } },
    { name: 'overflowing header', wire: 'deadbeef', headers: { 'apicurio.value.globalId': '9223372036854775808' } },
])('apicurio rejects $name', ({ wire, headers }) => {
    const failure = Framing.decodeApicurio(TOPIC, Buffer.from(wire, 'hex'), { width: 4, headers }).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual(failure.reason, { _tag: 'Serialization' });
    assert.strictEqual(failure.subject, TOPIC);
});
