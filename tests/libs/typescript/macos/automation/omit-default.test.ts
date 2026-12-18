import { assert, describe, it } from '@effect/vitest';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Drawing = Schema.Struct({ enabled: omitDefault(Schema.Boolean, true), labels: omitDefault.list(Schema.String), count: omitDefault(Schema.Int, 3), tags: omitDefault.optional(Schema.Array(Schema.String), []) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(omitDefault, () => {
    it.each([
        { name: 'fills each default but the optional one', given: {}, decoded: { enabled: true, labels: [], count: 3 }, encoded: {} },
        { name: 'writes no field holding its default', given: { enabled: true, labels: [], count: 3, tags: [] }, decoded: { enabled: true, labels: [], count: 3, tags: [] }, encoded: {} },
        { name: 'writes each field holding another value', given: { enabled: false, labels: ['circle'], count: 0, tags: ['ink'] }, decoded: { enabled: false, labels: ['circle'], count: 0, tags: ['ink'] }, encoded: { enabled: false, labels: ['circle'], count: 0, tags: ['ink'] } },
    ])('$name', ({ given, decoded, encoded }) => {
        const drawing = Schema.decodeSync(Drawing)(given);
        assert.deepStrictEqual<unknown>(drawing, decoded);
        assert.deepStrictEqual<unknown>(Schema.encodeSync(Drawing)(drawing), encoded);
    });

    it('constructs a value with its defaults', () => {
        assert.deepStrictEqual(Drawing.make({}), { enabled: true, labels: [], count: 3 });
    });
});
