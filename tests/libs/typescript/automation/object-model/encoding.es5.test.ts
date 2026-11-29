import { assert, describe, it } from '@effect/vitest';
import { encode } from '@rasm/object-model/encoding.es5';
import { Arbitrary, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Plain = Arbitrary.schema(Schema.Json).pipe(Arbitrary.map(structuredClone));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(encode, () => {
    it.prop('writes every finite number, string, list, and record as the JSON value JSON.stringify writes for it', { tree: Plain }, ({ tree }) => {
        const encoded = encode(tree, { reference: () => undefined });
        assert.isTrue(Schema.is(Schema.Json)(encoded));
        assert.strictEqual(JSON.stringify(encoded), JSON.stringify(tree));
    });

    it('writes an own __proto__ key as a key of the record', () => {
        const text = '{"__proto__":{"tint":40},"name":"Swatch"}';
        assert.strictEqual(JSON.stringify(encode(JSON.parse(text), { reference: () => undefined })), text);
    });

    it('writes a record holding a constructor key as that record', () => {
        assert.deepStrictEqual(encode({ constructor: 'Swatch', tint: 40 }, { reference: () => undefined }), { constructor: 'Swatch', tint: 40 });
    });

    it('writes NaN and both infinities as null, as JSON has no value for them', () => {
        assert.deepStrictEqual(encode({ ratio: Number.NaN, bounds: [Infinity, -Infinity, 0.5] }, { reference: () => undefined }), { ratio: null, bounds: [null, null, 0.5] });
    });
});
