import { assert, describe, it } from '@effect/vitest';
import { encode } from '@rasm/object-model/encode.es5';
import { Arbitrary, Schema } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [FIXTURES] ------------------------------------------------------------------------

const Plain = Arbitrary.schema(Schema.Json).pipe(Arbitrary.map(structuredClone));

// --- [TESTS] ---------------------------------------------------------------------------

describe(encode, () => {
    it.prop('writes the same JSON as the native serializer', { tree: Plain }, ({ tree }) => {
        const output = encode(tree);
        assert.isTrue(Schema.is(Schema.Json)(output));
        assert.strictEqual(Schema.encodeSync(Json)(output), Schema.encodeSync(Json)(tree));
    });

    it('keeps an own __proto__ key as data', () => {
        const text = '{"__proto__":{"tint":40},"name":"Swatch"}';
        const output = encode(Schema.decodeSync(Json)(text));
        assert.strictEqual(Schema.encodeSync(Json)(output), text);
        assert.strictEqual(Object.getPrototypeOf(output), Object.prototype);
    });

    it('writes a record holding a constructor key as a record', () => {
        assert.deepStrictEqual(encode({ constructor: 'Swatch', tint: 40 }), { constructor: 'Swatch', tint: 40 });
    });

    it.each([
        { subject: 'nonfinite numbers', value: { ratio: Number.NaN, bounds: [Infinity, -Infinity, 0.5] }, expected: { ratio: null, bounds: [null, null, 0.5] } },
        { subject: 'an undefined field', value: { first: undefined, last: 7 }, expected: { last: 7 } },
        { subject: 'undefined alone', value: undefined, expected: undefined },
        { subject: 'a sparse array with an explicit undefined', value: Object.assign([], { 1: 'Ink', 2: undefined, length: 4 }), expected: [null, 'Ink', null, null] },
    ])('writes $subject as native JSON does', ({ value, expected }) => {
        assert.deepStrictEqual(encode(value), expected);
    });

    it('writes a child two branches share once in each', () => {
        const swatch = { name: 'Teal', tint: 25 };
        assert.deepStrictEqual(encode({ left: swatch, right: { swatch } }), { left: swatch, right: { swatch } });
    });

    it('refuses an object that holds itself', () => {
        const cyclic = {
            get child(): unknown {
                return cyclic;
            },
        };
        assert.throws(() => {
            encode(cyclic);
        }, TypeError);
    });

    it('writes a record without a prototype by its fields', () => {
        const swatch = { tint: 80 };
        Object.setPrototypeOf(swatch, null);
        assert.deepStrictEqual(encode(swatch), Object.fromEntries(Object.entries(swatch)));
    });

    it('writes a host object by its text', () => {
        class Ink {
            readonly name = 'Spot Orange';
            readonly tint = 63;

            toString() {
                return this.name;
            }
        }

        assert.strictEqual(encode(new Ink()), 'Spot Orange');
    });

    it('passes toJSON the key that holds it, empty at the root', () => {
        const host = { toJSON: (key: string) => `<${key}>` };
        assert.deepStrictEqual(encode({ swatch: host, list: [host] }), { swatch: '<swatch>', list: ['<0>'] });
        assert.strictEqual(encode(host), '<>');
    });

    it.each([{ type: 'Swatch' }, null])('writes host description %j before a replacement or toJSON', (description) => {
        const host = { toJSON: () => 'serializer' };
        assert.deepStrictEqual(encode(host, { describe: () => description, replace: () => 'replacement' }), description);
    });

    it('writes the replacement of a host object in place of its toJSON', () => {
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

    it('reads each field and list item of a host value once', () => {
        const fields = ['title', 'swatches', '0', 'tint', '1', 'ink'];
        const onRead = vi.fn<(field: string) => void>();
        const recordReads = <T extends object>(value: T): T =>
            new Proxy(value, {
                get: (target, field, receiver) => {
                    onRead(String(field));
                    return Reflect.get(target, field, receiver);
                },
            });
        encode(recordReads({ title: 'Cover', swatches: recordReads([recordReads({ tint: 40 }), recordReads({ ink: 'Teal' })]) }));
        assert.sameMembers(
            onRead.mock.calls.flat().filter((field) => fields.includes(field)),
            fields,
        );
    });

    it('omits a property that throws when read', () => {
        const broken = {
            first: 6,
            get hidden(): never {
                throw new Error('not supported');
            },
            last: 19,
        };
        assert.deepStrictEqual(encode(broken), { first: 6, last: 19 });
    });

    it('writes fields of an object whose toJSON throws when read', () => {
        const broken = {
            name: 'Ink',
            get toJSON(): never {
                throw new Error('not supported');
            },
        };
        assert.deepStrictEqual(encode(broken), { name: 'Ink' });
    });
});
