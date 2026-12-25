import { expect, it } from '@effect/vitest';
import { JsonSchemaFormat } from '@rasm/schema-registry/formats/json';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.Struct({ sku: Schema.String, quantity: Schema.FiniteFromString }).annotate({ identifier: 'Line', 'confluent:tags': ['inventory'], 'confluent:rules': [{ name: 'positive', expr: 'this.quantity > 0' }] });
const Order = Schema.Struct({ primary: Line, secondary: Line, note: Schema.optionalKey(Schema.String) }).annotate({ identifier: 'Order' });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { dialect: 'draft-2020-12' as const, schemaUri: 'https://json-schema.org/draft/2020-12/schema', definitions: '$defs', other: 'definitions' },
    { dialect: 'draft-07' as const, schemaUri: 'http://json-schema.org/draft-07/schema#', definitions: 'definitions', other: '$defs' },
])('states wire types in $dialect with the root inline, its definitions keyword and Confluent annotations', ({ dialect, schemaUri, definitions, other }) => {
    const document = Schema.decodeSync(Schema.fromJsonString(Schema.JsonObject))(new JsonSchemaFormat(Order, { dialect }).info.schema);

    expect(document).toMatchObject({
        $schema: schemaUri,
        title: 'Order',
        type: 'object',
        required: ['primary', 'secondary'],
        properties: { primary: { $ref: `#/${definitions}/Line` }, secondary: { $ref: `#/${definitions}/Line` }, note: { type: 'string' } },
        [definitions]: { Line: { type: 'object', required: ['sku', 'quantity'], properties: { sku: { type: 'string' }, quantity: { type: 'string' } }, 'confluent:tags': ['inventory'], 'confluent:rules': [{ name: 'positive', expr: 'this.quantity > 0' }] } },
    });
    expect(document).not.toHaveProperty(other);
});
