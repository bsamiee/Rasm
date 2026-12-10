import { assert, it } from '@effect/vitest';
import { EventCatalog } from '@rasm/cloudevents/catalog';
import { CloudEvent } from '@rasm/cloudevents/event';
import { Extension } from '@rasm/cloudevents/extension';
import { Effect, Option, Result, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Order = Schema.Struct({ quantity: Schema.NumberFromString.check(Schema.isInt()), sku: Schema.NonEmptyString });
const catalog = new EventCatalog({
    definitions: {
        'order.placed': { source: '/orders', datacontenttype: 'application/json', dataschema: 'https://example.org/order.json', data: Order, extensions: Extension.Partitioning },
        'order.cancelled': { data: Schema.Struct({ reason: Schema.NonEmptyString }) },
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'applies catalog defaults, validates typed data, and encodes it to the declared wire schema',
    { quantity: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 1000 })) },
    ({ quantity }) => {
        const event = Result.getOrThrow(catalog.make({ type: 'order.placed', id: 'order-17', data: { quantity, sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' } }));
        assert.deepStrictEqual(event.attributes, {
            specversion: '1.0',
            type: 'order.placed',
            id: 'order-17',
            source: '/orders',
            datacontenttype: 'application/json',
            dataschema: 'https://example.org/order.json',
            partitionkey: 'region-7',
        });
        assert.deepStrictEqual(event.data, Option.some({ quantity, sku: 'SKU-39' }));
        assert.strictEqual(catalog.is(event), true);
        const wire = Result.getOrThrow(catalog.encode(event));
        assert.deepStrictEqual(wire.data, Option.some({ quantity: String(quantity), sku: 'SKU-39' }));
    },
    { arbitrary: { seed: 302 } },
);

it('explicit source overrides catalog defaults', () => {
    const event = Result.getOrThrow(catalog.make({ type: 'order.placed', id: 'order-17', source: '/orders/import', data: { quantity: 3, sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' } }));
    assert.strictEqual(event.source, '/orders/import');
});

it('requires explicit source when the definition omits it', () => {
    const failure = catalog.make({ type: 'order.cancelled', id: 'order-17', data: { reason: 'out of stock' } }).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, 'Malformed');
    assert.strictEqual(failure.subject, 'source');
});

it.each([
    { type: 'order.unknown', data: { quantity: '3', sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' }, reason: 'UnknownEventType', subject: 'order.unknown' },
    { type: 'order.placed', data: { quantity: 'wrong', sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' }, reason: 'Malformed', subject: 'data' },
    { type: 'order.placed', data: { quantity: '3', sku: 'SKU-39' }, extensions: {}, reason: 'Malformed', subject: 'partitionkey' },
])('refuses $reason in $subject during catalog decode', ({ type, data, extensions, reason, subject }) => {
    const event = CloudEvent.make({ id: 'order-17', source: '/orders', type, data: Option.some(data), extensions });
    const failure = catalog.decode(event).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, reason);
    assert.strictEqual(failure.subject, subject);
});

it('does not recognize a catalog event without its required data', () => {
    const event = CloudEvent.make({ id: 'order-17', source: '/orders', type: 'order.placed', extensions: { partitionkey: 'region-7' } });
    assert.isFalse(catalog.is(event));
});

it('refuses to encode a catalog event without its required data', () => {
    const event = CloudEvent.make({ id: 'order-17', source: '/orders', type: 'order.placed', extensions: { partitionkey: 'region-7' } });
    const failure = catalog.encode(event).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual(failure.reason, { _tag: 'Malformed' });
    assert.strictEqual(failure.subject, 'data');
});

it.each([
    { type: 'heartbeat', definition: {} },
    { type: 'status', definition: { data: Schema.UndefinedOr(Schema.String) } },
])('permits absent data when $type has no required data schema', ({ type, definition }) => {
    const optional = new EventCatalog({ definitions: { [type]: definition } });
    const event = CloudEvent.make({ id: 'order-17', source: '/orders', type });
    assert.isTrue(optional.is(event));
    assert.deepStrictEqual(Result.getOrThrow(optional.encode(event)).data, Option.none());
    assert.isUndefined(Result.getOrThrow(optional.decode(event)).data);
});

it.effect(
    'routes a decoded order to its event-specific handler, not the sibling handler',
    Effect.fnUntraced(function* () {
        const handle = catalog.handle({
            'order.placed': ({ data, extensions }) => Effect.succeed(`${extensions.partitionkey}:${data.sku}:${data.quantity + 2}`),
            'order.cancelled': ({ data }) => Effect.succeed(`cancelled:${data.reason}`),
        });
        const placed = CloudEvent.make({ type: 'order.placed', id: 'order-17', source: '/orders', data: Option.some({ quantity: '3', sku: 'SKU-39' }), extensions: { partitionkey: 'region-7' } });
        const cancelled = CloudEvent.make({ type: 'order.cancelled', id: 'order-18', source: '/orders', data: Option.some({ reason: 'out of stock' }) });
        assert.strictEqual(yield* handle(placed), 'region-7:SKU-39:5');
        assert.strictEqual(yield* handle(cancelled), 'cancelled:out of stock');
    }),
);

it('publishes the encoded payload JSON Schema rather than the transformed type', () => {
    const schemas = catalog.jsonSchemas();
    assert.strictEqual(schemas['order.placed'].dialect, 'draft-2020-12');
    assert.deepInclude(schemas['order.placed'].schema, { type: 'object', required: ['quantity', 'sku'] });
    assert.deepInclude(schemas['order.placed'].schema, { properties: { quantity: { type: 'string' }, sku: { type: 'string', minLength: 1 } } });
});
