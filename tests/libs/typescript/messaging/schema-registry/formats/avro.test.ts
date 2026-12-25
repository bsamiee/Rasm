import { assert, it } from '@effect/vitest';
import { AvroSchemaFormat } from '@rasm/schema-registry/formats/avro';
import { Effect, Schema, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [FIXTURES] ------------------------------------------------------------------------

const written: ConstructorParameters<typeof AvroSchemaFormat>[1]['definition'] = {
    type: 'record',
    name: 'Stock',
    fields: [
        { name: 'sku', type: 'string' },
        { name: 'count', type: 'int' },
        { name: 'retired', type: 'boolean' },
    ],
};
const stock = new AvroSchemaFormat(Schema.Struct({ count: Schema.Int, sku: Schema.String, warehouse: Schema.String }), {
    definition: {
        type: 'record',
        name: 'Stock',
        fields: [
            { name: 'count', type: 'long' },
            { name: 'sku', type: 'string' },
            { name: 'warehouse', type: 'string', default: 'central' },
        ],
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads what an older writer wrote in its own order, types and fields, filling the default',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(yield* Schema.decodeEffect(stock.binary({ writer: written }))(Uint8Array.fromHex('06772d393501')), { count: -27, sku: 'w-9', warehouse: 'central' });
    }),
);

it.effect(
    'writes fields in schema order with zigzag integers',
    Effect.fnUntraced(function* () {
        assert.strictEqual((yield* Schema.encodeEffect(stock.binary())({ count: -27, sku: 'w-9', warehouse: 'south' })).toHex(), '3506772d390a736f757468');
    }),
);

it.effect(
    'refuses a value at every field of the wrong type',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Schema.encodeUnknownEffect(new AvroSchemaFormat(Schema.Unknown, { definition: written }).binary())({ sku: 22, count: 'wrong', retired: false }));
        assert.sameDeepMembers(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['count'], ['sku']],
        );
    }),
);

it.effect(
    'refuses bytes cut short rather than returning part of a record',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Schema.decodeEffect(stock.binary())(Uint8Array.fromHex('360661')));
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [[]],
        );
    }),
);
