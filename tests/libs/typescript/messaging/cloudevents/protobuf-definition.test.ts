import { assert, it } from '@effect/vitest';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import { EventCatalog } from '@rasm/cloudevents/catalog';
import { CloudEvent } from '@rasm/cloudevents/event';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { protobufDefinition } from '@rasm/cloudevents/protobuf-definition';
import { Array, Option, Result, Schema, SchemaIssue } from 'effect';
import { ProtobufDescriptor } from 'effect/protobuf';

// --- [VALUES] --------------------------------------------------------------------------

const { LABEL_OPTIONAL } = ProtobufDescriptor.FieldDescriptorProto_Label;
const { TYPE_INT32, TYPE_STRING } = ProtobufDescriptor.FieldDescriptorProto_Type;

// --- [TYPES] ---------------------------------------------------------------------------

const Order = Schema.Struct({ quantity: Schema.Int.check(Schema.isGreaterThan(0)), sku: Schema.NonEmptyString });

// --- [FIXTURES] ------------------------------------------------------------------------

const registry = Result.getOrThrow(
    ProtobufDescriptor.make([
        {
            name: 'order.proto',
            package: 'shop',
            syntax: 'proto3',
            message_type: [
                {
                    name: 'Order',
                    field: [
                        { name: 'quantity', number: 1, label: LABEL_OPTIONAL, type: TYPE_INT32 },
                        { name: 'sku', number: 2, label: LABEL_OPTIONAL, type: TYPE_STRING },
                    ],
                },
            ],
        },
    ]),
);

const catalog = new EventCatalog({ definitions: { 'order.placed': { source: '/orders', ...protobufDefinition(Option.getOrThrow(Option.fromUndefinedOr(registry.getMessage('shop.Order'))), Order) } } });

const message = Uint8Array.fromHex('089601120774657374696e67');

// --- [TESTS] ---------------------------------------------------------------------------

it('writes typed data as the documented bytes of its message, named by its type URL', () => {
    const orderEvent = Result.getOrThrow(catalog.of({ type: 'order.placed', id: 'order-17', data: { quantity: 150, sku: 'testing' } }));
    const wire = Result.getOrThrow(catalog.encode(orderEvent));
    assert.deepStrictEqual([wire.datacontenttype, wire.dataschema, wire.data], ['application/protobuf', 'https://type.googleapis.com/shop.Order', Option.some(message)]);
});

it.each([
    { carrier: 'Protobuf', carry: (event: CloudEvent) => Result.flatMap(ProtobufFormat.encode(event), ({ body }) => ProtobufFormat.decode(body)) },
    { carrier: 'HTTP', carry: (event: CloudEvent) => Result.flatMap(ProtocolBinding.http.encode(event), ({ headers, body }) => ProtocolBinding.http.decode({ headers, body: Option.getOrNull(body) })).pipe(Result.map(Array.getUnsafe(0))) },
])('reads the message an event carried over $carrier into its domain type', ({ carry }) => {
    const messageEvent = CloudEvent.make({ type: 'order.placed', id: 'order-17', source: '/orders', datacontenttype: 'application/protobuf', dataschema: 'https://type.googleapis.com/shop.Order', data: Option.some(message) });
    const decodedOrder = Result.flatMap(carry(messageEvent), (event) => catalog.decode(event));
    assert.deepStrictEqual(Result.getOrThrow(decodedOrder).data, { quantity: 150, sku: 'testing' });
});

it.each([
    { label: 'cut short', bytes: message.subarray(0, -1), path: ['sku'] },
    { label: 'its schema refuses', bytes: message.subarray(3), path: ['quantity'] },
])('refuses a message $label at the field $path', ({ bytes, path }) => {
    const failure = Schema.decodeResult(catalog.definitions['order.placed'].data)(bytes).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual(
        SchemaIssue.makeFormatterStandardSchemaV1()(failure.issue).issues.map((issue) => issue.path),
        [path],
    );
});
