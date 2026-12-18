import { assert, it } from '@effect/vitest';
import { Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

await import('#/fake-application');
const { RequestPayloads } = await import('@rasm/indesign/requests/payloads');

// --- [COMPOSITION] ---------------------------------------------------------------------

it('honors Inspect offset, limit and default all-slice through its public decoded request', () => {
    const items = ['A', 'B', 'C', 'D', 'E'];
    assert.deepStrictEqual(Schema.decodeSync(RequestPayloads.Inspect)({ target: '/', slice: { offset: 1, limit: 2 } }).slice.of(items), ['B', 'C']);
    assert.deepStrictEqual(Schema.decodeSync(RequestPayloads.Inspect)({ target: '/' }).slice.of(items), items);
    assert.throws(() => {
        Schema.decodeSync(RequestPayloads.Inspect)({ target: '/', slice: { offset: 0, limit: 0 } });
    });
});
