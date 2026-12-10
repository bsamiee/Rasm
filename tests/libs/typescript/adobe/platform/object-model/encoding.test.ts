import { assert, describe, it } from '@effect/vitest';
import { encode } from '@rasm/object-model/encode.es5';
import { Arbitrary, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Plain = Arbitrary.schema(Schema.Json).pipe(Arbitrary.map(structuredClone));
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(encode, () => {
    it.prop(
        'writes every finite number, string, list, and record as the same JSON value as the native serializer',
        { tree: Plain },
        ({ tree }) => {
            const encoded = encode(tree);
            assert.isTrue(Schema.is(Schema.Json)(encoded));
            assert.strictEqual(Schema.encodeSync(Json)(encoded), Schema.encodeSync(Json)(tree));
        },
        { arbitrary: { seed: 2026 } },
    );

    it('preserves an own __proto__ key as data without changing the encoded record prototype', () => {
        const text = '{"__proto__":{"tint":40},"name":"Swatch"}';
        const encoded = encode(Schema.decodeSync(Json)(text));
        assert.strictEqual(Schema.encodeSync(Json)(encoded), text);
        assert.strictEqual(Object.getPrototypeOf(encoded), Object.prototype);
    });

    it('writes a record holding a constructor key as a record', () => {
        assert.deepStrictEqual(encode({ constructor: 'Swatch', tint: 40 }), { constructor: 'Swatch', tint: 40 });
    });

    it.each([
        { partition: 'nonfinite numbers', value: { ratio: Number.NaN, bounds: [Infinity, -Infinity, 0.5] }, expected: { ratio: null, bounds: [null, null, 0.5] } },
        { partition: 'undefined array elements', value: ['first', undefined, 'last'], expected: ['first', null, 'last'] },
        { partition: 'undefined record field', value: { first: undefined, last: 7 }, expected: { last: 7 } },
        { partition: 'top-level undefined', value: undefined, expected: undefined },
    ])('matches native JSON for $partition', ({ value, expected }) => {
        assert.deepStrictEqual(encode(value), expected);
    });

    it('keeps both holes and trailing holes in a sparse array', () => {
        const values: unknown[] = [];
        values[1] = 'Ink';
        values.length = 4;
        assert.deepStrictEqual(encode(values), [null, 'Ink', null, null]);
    });

    it('duplicates a shared child on independent branches, not treating the diamond as circular', () => {
        const swatch = { name: 'Teal', tint: 25 };
        assert.deepStrictEqual(encode({ left: swatch, right: { swatch } }), { left: { name: 'Teal', tint: 25 }, right: { swatch: { name: 'Teal', tint: 25 } } });
    });

    it('rejects a circular ancestor rather than dropping its child', () => {
        const cyclic = {
            get child(): unknown {
                return cyclic;
            },
        };
        assert.throws(
            () => {
                encode(cyclic);
            },
            TypeError,
            /circular structure/iu,
        );
    });

    it('serializes null-prototype records by their own enumerable fields', () => {
        const swatch = { tint: 80 };
        Object.setPrototypeOf(swatch, null);
        assert.deepStrictEqual(encode(swatch), { tint: 80 });
    });

    it('formats a non-plain host object using its textual representation', () => {
        class Ink {
            readonly tint = 63;
            readonly name = 'Spot Orange';
            toString() {
                return this.name;
            }
        }
        assert.strictEqual(encode(new Ink()), 'Spot Orange');
    });

    it('passes JSON property and array indexes to toJSON and uses the empty root key', () => {
        const host = { toJSON: (key: string) => `<${key}>` };
        assert.deepStrictEqual(encode({ swatch: host, list: [host] }), { swatch: '<swatch>', list: ['<0>'] });
        assert.strictEqual(encode(host), '<>');
    });

    it('uses a host description in preference to replacement or toJSON', () => {
        const host = { toJSON: () => 'serializer' };
        assert.deepStrictEqual(encode(host, { describe: () => ({ type: 'Swatch' }), replace: () => 'replacement' }), { type: 'Swatch' });
    });

    it('traverses a host replacement recursively and suppresses the original toJSON', () => {
        const host = { toJSON: () => 'serializer' };
        const label = { toJSON: (key: string) => key };
        const replacement = { tint: Infinity, label };
        const replacements = new Map<object, unknown>([
            [host, replacement],
            [replacement, replacement],
            [label, label],
        ]);
        assert.deepStrictEqual(encode(host, { replace: (value) => replacements.get(value) }), { tint: null, label: 'label' });
    });

    it('omits an inaccessible property but preserves neighboring values', () => {
        const broken = {
            first: 6,
            get hidden(): never {
                throw new Error('not supported');
            },
            last: 19,
        };
        assert.deepStrictEqual(encode(broken), { first: 6, last: 19 });
    });

    it('falls back to enumerable fields when retrieving toJSON itself fails', () => {
        const broken = {
            name: 'Ink',
            get toJSON(): never {
                throw new Error('not supported');
            },
        };
        assert.deepStrictEqual(encode(broken), { name: 'Ink' });
    });

    it.each([
        {
            partition: 'describe',
            encodeValue: () =>
                encode(
                    {},
                    {
                        describe: () => {
                            throw new RangeError('host failure');
                        },
                    },
                ),
        },
        {
            partition: 'replace',
            encodeValue: () =>
                encode(
                    {},
                    {
                        replace: () => {
                            throw new RangeError('host failure');
                        },
                    },
                ),
        },
        {
            partition: 'toJSON',
            encodeValue: () =>
                encode({
                    toJSON: () => {
                        throw new RangeError('host failure');
                    },
                }),
        },
    ])('propagates a $partition exception to the caller', ({ encodeValue }) => {
        assert.throws(
            () => {
                encodeValue();
            },
            RangeError,
            'host failure',
        );
    });
});
