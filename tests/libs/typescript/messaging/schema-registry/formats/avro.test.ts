import { assert, it } from '@effect/vitest';
import { AvroSchemaFormat } from '@rasm/schema-registry/formats/avro';
import { SchemaRegistry } from '@rasm/schema-registry/registry';
import avro from 'avsc';
import { Effect, Schema, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [FIXTURES] ------------------------------------------------------------------------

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

const writerDefinition: ConstructorParameters<typeof AvroSchemaFormat>[1]['definition'] = {
    type: 'record',
    name: 'Stock',
    fields: [
        { name: 'sku', type: 'string' },
        { name: 'count', type: 'int' },
        { name: 'retired', type: 'boolean' },
    ],
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads what an older writer wrote in its own order, types and fields, filling the default',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(yield* Schema.decodeEffect(stock.binary({ writer: writerDefinition }))(Uint8Array.fromHex('06772d393501')), { count: -27, sku: 'w-9', warehouse: 'central' });
    }),
);

it.effect(
    'reads an older record that holds a type of another definition',
    Effect.fnUntraced(function* () {
        const registry = { 'shop.Money': avro.Type.forSchema({ type: 'record', name: 'shop.Money', fields: [{ name: 'cents', type: 'long' }] }) };
        const pricedDefinition = (...fields: readonly { readonly name: string; readonly type: string; readonly default?: string }[]) => ({ type: 'record' as const, name: 'shop.Priced', fields: [...fields, { name: 'price', type: 'shop.Money' }] });
        const format = new AvroSchemaFormat(Schema.Struct({ note: Schema.String, price: Schema.Struct({ cents: Schema.Int }) }), { definition: pricedDefinition({ name: 'note', type: 'string', default: 'none' }) });
        assert.deepStrictEqual(yield* Schema.decodeEffect(format.binary({ registry, writer: pricedDefinition() }))(Uint8Array.fromHex('f403')), { note: 'none', price: { cents: 250 } });
    }),
);

it.effect(
    'carries a map entry named __proto__ through a codec',
    Effect.fnUntraced(function* () {
        const { codec } = yield* SchemaRegistry;
        const { encode, decode } = yield* codec(new AvroSchemaFormat(Schema.Record(Schema.String, Schema.String), { definition: { type: 'map', values: 'string' } }), { autoRegisterSchemas: true });
        const labels: (readonly [string, string])[] = [
            ['__proto__', 'kept'],
            ['sku', 'w-9'],
        ];
        const { payload } = yield* encode('labels', Object.fromEntries(labels));
        assert.sameDeepMembers(Object.entries(yield* decode('labels', payload)), labels);
    }, Effect.provide(SchemaRegistry.layerMemory())),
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
        const failure = yield* Effect.flip(Schema.encodeUnknownEffect(new AvroSchemaFormat(Schema.Unknown, { definition: writerDefinition }).binary())({ sku: 22, count: 'wrong', retired: false }));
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
