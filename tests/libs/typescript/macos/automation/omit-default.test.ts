import { assert, describe, it } from '@effect/vitest';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Drawing = Schema.Struct({ enabled: omitDefault(Schema.Boolean, true), labels: omitDefault(Schema.Array(Schema.String), []), count: omitDefault(Schema.Int, 3), tags: omitDefault(Schema.Array(Schema.String), [], { decode: 'absent' }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeSync(Drawing);
const encode = Schema.encodeSync(Drawing);

// --- [TESTS] ---------------------------------------------------------------------------

describe(omitDefault, () => {
    it.each([
        { name: 'fills each default but the optional one', input: {}, decoded: { enabled: true, labels: [], count: 3 }, encoded: {} },
        { name: 'writes no field holding its default', input: { enabled: true, labels: [], count: 3, tags: [] }, decoded: { enabled: true, labels: [], count: 3, tags: [] }, encoded: {} },
        { name: 'writes each field holding another value', input: { enabled: false, labels: ['circle'], count: 0, tags: ['ink'] }, decoded: { enabled: false, labels: ['circle'], count: 0, tags: ['ink'] }, encoded: { enabled: false, labels: ['circle'], count: 0, tags: ['ink'] } },
    ])('$name', ({ input, decoded, encoded }) => {
        assert.deepStrictEqual<unknown>(decode(input), decoded);
        assert.deepStrictEqual<unknown>(encode(decoded), encoded);
    });

    it('fills missing construction defaults and preserves explicit false and zero', () => {
        assert.deepStrictEqual(Drawing.make({ enabled: false, count: 0 }), { enabled: false, labels: [], count: 0 });
    });
});
