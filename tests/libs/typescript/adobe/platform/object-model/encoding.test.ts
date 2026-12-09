import { assert, describe, it } from '@effect/vitest';
import { encode } from '@rasm/object-model/encode.es5';
import { Arbitrary, Formatter, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Plain = Arbitrary.schema(Schema.Json).pipe(Arbitrary.map(structuredClone));
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(encode, () => {
    it.prop(
        'writes every finite number, string, list, and record as JSON value JSON.stringify writes for it',
        { tree: Plain },
        ({ tree }) => {
            const encoded = encode(tree);
            assert.isTrue(Schema.is(Schema.Json)(encoded));
            assert.strictEqual(Formatter.formatJson(encoded), Formatter.formatJson(tree));
        },
        { arbitrary: { seed: 2026 } },
    );

    it('writes own __proto__ key as key of record', () => {
        const text = '{"__proto__":{"tint":40},"name":"Swatch"}';
        assert.strictEqual(Formatter.formatJson(encode(Schema.decodeSync(Json)(text))), text);
    });

    it('writes record holding constructor key as that record', () => {
        assert.deepStrictEqual(encode({ constructor: 'Swatch', tint: 40 }), { constructor: 'Swatch', tint: 40 });
    });

    it('writes NaN and both infinities as null', () => {
        assert.deepStrictEqual(encode({ ratio: Number.NaN, bounds: [Infinity, -Infinity, 0.5] }), { ratio: null, bounds: [null, null, 0.5] });
    });
});
