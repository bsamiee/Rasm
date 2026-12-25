import { Buffer } from 'node:buffer';
import { assert, it } from '@effect/vitest';
import { ConfluentWireFormat } from '@rasm/schema-registry/wire-formats/confluent';
import { Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const payload = Buffer.from('deadbeef', 'hex');
const guid = '01234567-89ab-4cde-8f01-23456789abcd';

// --- [TESTS] ---------------------------------------------------------------------------

it('frames nested Protobuf indexes between the network-order ID and the payload', () => {
    const framed = Buffer.from('000102030404028001deadbeef', 'hex');
    const identity = { id: 16_909_060, messageIndexes: [1, 64] };
    const protobuf = { schemaType: 'PROTOBUF' };
    assert.deepStrictEqual(Result.getOrThrow(new ConfluentWireFormat().encode('ledger', payload, identity, protobuf)), { payload: framed, headers: {} });
    assert.deepInclude(Result.getOrThrow(new ConfluentWireFormat().decode('ledger', framed, protobuf)), { ...identity, payload });
});

it('carries a key GUID in the key header, reading the last of repeated ones', () => {
    const header = Buffer.from('010123456789ab4cde8f0123456789abcd', 'hex');
    assert.deepStrictEqual(Result.getOrThrow(new ConfluentWireFormat('header').encode('ledger', payload, { guid }, { serdeType: 'KEY', headers: { trace: 'held' } })), { payload, headers: { trace: 'held', __key_schema_id: header } });
    assert.deepInclude(Result.getOrThrow(new ConfluentWireFormat().decode('ledger', payload, { serdeType: 'KEY', headers: { __key_schema_id: [Buffer.from('00ffffffff', 'hex'), header] } })), { guid, payload });
});

it.each([
    { name: 'a frame of another magic byte', wire: '0201020304' },
    { name: 'a negative ID', wire: '00ffffffff' },
    { name: 'a frame cut short', wire: '000102' },
])('refuses $name', ({ wire }) => {
    const failure = new ConfluentWireFormat().decode('ledger', Buffer.from(wire, 'hex')).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Serialization' }, 'ledger']);
});

it.each([
    { name: 'no ID', placement: 'payload' as const, identity: {} },
    { name: 'a fractional ID', placement: 'payload' as const, identity: { id: 1.5 } },
    { name: 'an ID past four bytes', placement: 'payload' as const, identity: { id: 2_147_483_648 } },
    { name: 'a malformed GUID', placement: 'header' as const, identity: { guid: 'invalid-guid' } },
    { name: 'a negative Protobuf index', placement: 'payload' as const, identity: { id: 4, messageIndexes: [-1] } },
])('refuses to write $name', ({ placement, identity }) => {
    const failure = new ConfluentWireFormat(placement).encode('ledger', payload, identity).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Serialization' }, 'ledger']);
});
