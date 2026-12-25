import { Buffer } from 'node:buffer';
import { assert, it } from '@effect/vitest';
import { ApicurioWireFormat } from '@rasm/schema-registry/wire-formats/apicurio';
import { Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const payload = Buffer.from('deadbeef', 'hex');

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { width: 4 as const, id: 0, wire: '0000000000' },
    { width: 4 as const, id: 2_147_483_647, wire: '007fffffff' },
    { width: 8 as const, id: 9_007_199_254_740_991, wire: '00001fffffffffffff' },
])('frames ID $id in $width signed big-endian bytes', ({ width, id, wire }) => {
    const wireFormat = new ApicurioWireFormat({ width });
    assert.strictEqual(Result.getOrThrow(wireFormat.encode('ledger', payload, { id })).payload.toString('hex'), `${wire}deadbeef`);
    assert.deepStrictEqual(Result.getOrThrow(wireFormat.decode('ledger', Buffer.from(`aabb${wire}deadbeefcc`, 'hex').subarray(2, -1))), { id, payload });
});

it.each([
    { name: 'binary, viewed at an offset', serdeType: 'VALUE' as const, headers: { 'apicurio.value.contentId': Buffer.from('ff00000102ee', 'hex').subarray(1, -1) }, id: 258 },
    { name: 'of eight bytes', serdeType: 'KEY' as const, headers: { 'apicurio.key.contentId': Buffer.from('0000000000000102', 'hex') }, id: 258 },
    { name: 'as decimal text', serdeType: 'VALUE' as const, headers: { 'apicurio.value.contentId': Buffer.from('258', 'utf-8') }, id: 258 },
    { name: 'repeated, the last one counting', serdeType: 'KEY' as const, headers: { 'apicurio.key.contentId': ['1', '77'] }, id: 77 },
])('reads a header ID $name, leaving the payload whole', ({ serdeType, headers, id }) => {
    assert.deepStrictEqual(Result.getOrThrow(new ApicurioWireFormat().decode('ledger', payload, { serdeType, headers })), { id, payload });
});

it.each([
    { name: 'its own kind, under a header of the other as well', headers: { 'apicurio.value.globalId': '997', 'apicurio.value.contentId': '998' }, message: { id: 997, payload: Buffer.from('0000000102deadbeef', 'hex') } },
    { name: 'the other kind by its name, taking no frame off the payload', headers: { 'apicurio.value.contentId': '998' }, message: { contentId: 998, payload: Buffer.from('0000000102deadbeef', 'hex') } },
    { name: 'the frame, under a header of the other serde', headers: { 'apicurio.key.globalId': '999' }, message: { id: 258, payload } },
])('reads the ID of $name', ({ headers, message }) => {
    assert.deepStrictEqual(Result.getOrThrow(new ApicurioWireFormat({ idOption: 'globalId' }).decode('ledger', Buffer.from('0000000102deadbeef', 'hex'), { headers })), message);
});

it.each([
    { name: 'a frame cut short', width: 4 as const, wire: '00010203', headers: {} },
    { name: 'a frame of another magic byte', width: 4 as const, wire: '0100000001', headers: {} },
    { name: 'a frame of another magic byte before eight', width: 8 as const, wire: '010000000000000001', headers: {} },
    { name: 'a negative ID', width: 4 as const, wire: '00ffffffff', headers: {} },
    { name: 'an ID no number holds exactly', width: 8 as const, wire: '000020000000000001', headers: {} },
    { name: 'a header that is no number', width: 4 as const, wire: 'deadbeef', headers: { 'apicurio.value.contentId': 'garbage' } },
])('refuses $name', ({ width, wire, headers }) => {
    const failure = new ApicurioWireFormat({ width }).decode('ledger', Buffer.from(wire, 'hex'), { headers }).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Serialization' }, 'ledger']);
});

it('refuses to write an ID past its width', () => {
    const failure = new ApicurioWireFormat().encode('ledger', payload, { id: 2_147_483_648 }).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual(failure.reason, { _tag: 'Serialization' });
});
