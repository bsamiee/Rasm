import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { EventCatalog } from '@rasm/cloudevents/catalog';
import { CloudEvent } from '@rasm/cloudevents/event';
import { Extension } from '@rasm/cloudevents/extension';
import { DateTime, Effect, Option, Result, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { TestClock } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Order = Schema.Struct({ quantity: Schema.NumberFromString.check(Schema.isInt()), sku: Schema.NonEmptyString });

// --- [FIXTURES] ------------------------------------------------------------------------

const catalog = new EventCatalog({ definitions: { 'order.placed': { source: '/orders', datacontenttype: 'application/json', dataschema: 'https://example.org/order.json', data: Order, extensions: Extension.Partitioning }, 'order.cancelled': { data: Schema.Struct({ reason: Schema.NonEmptyString }) } } });

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('applies catalog defaults, validates typed data, and encodes it to the declared wire schema', { quantity: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 1000 })) }, ({ quantity }) => {
    const event = Result.getOrThrow(catalog.of({ type: 'order.placed', id: 'order-17', data: { quantity, sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' } }));
    assert.deepStrictEqual(event.attributes(), { specversion: '1.0', type: 'order.placed', id: 'order-17', source: '/orders', datacontenttype: 'application/json', dataschema: 'https://example.org/order.json', partitionkey: 'region-7' });
    assertSome(event.data, { quantity, sku: 'SKU-39' });
    assert.strictEqual(catalog.is(event), true);
    const wire = Result.getOrThrow(catalog.encode(event));
    assertSome(wire.data, { quantity: String(quantity), sku: 'SKU-39' });
});

it.effect(
    'creates an event at the clock time with catalog defaults',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(Date.parse('2025-05-01T10:00:00Z'));
        const event = yield* catalog.create({ type: 'order.placed', data: { quantity: 4, sku: 'SKU-7' }, extensions: { partitionkey: 'east' } });
        assert.strictEqual(event.source, '/orders');
        assert.deepStrictEqual(event.time, DateTime.makeUnsafe('2025-05-01T10:00:00.000Z'));
        assertSome(event.data, { quantity: 4, sku: 'SKU-7' });
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it('explicit source overrides catalog defaults', () => {
    const event = Result.getOrThrow(catalog.of({ type: 'order.placed', id: 'order-17', source: '/orders/import', data: { quantity: 3, sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' } }));
    assert.strictEqual(event.source, '/orders/import');
});

it('requires explicit source when the definition omits it', () => {
    const failure = catalog.of({ type: 'order.cancelled', id: 'order-17', data: { reason: 'out of stock' } }).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, 'Malformed');
    assert.strictEqual(failure.subject, 'source');
});

it.each([
    { type: 'order.unknown', data: { quantity: '3', sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' }, reason: 'UnknownEventType', subject: 'order.unknown' },
    { type: 'order.placed', data: { quantity: 'wrong', sku: 'SKU-39' }, extensions: { partitionkey: 'region-7' }, reason: 'Malformed', subject: 'data' },
    { type: 'order.placed', data: { quantity: '3', sku: 'SKU-39' }, extensions: {}, reason: 'Malformed', subject: 'extensions' },
])('refuses $reason in $subject during catalog decode', ({ type, data, extensions, reason, subject }) => {
    const event = CloudEvent.make({ id: 'order-17', source: '/orders', type, data: Option.some(data), extensions });
    const failure = catalog.decode(event).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, reason);
    assert.strictEqual(failure.subject, subject);
});

it('does not recognize or encode a catalog event without its required data', () => {
    const event = CloudEvent.make({ id: 'order-17', source: '/orders', type: 'order.placed', extensions: { partitionkey: 'region-7' } });
    assert.isFalse(catalog.is(event));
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
    assertNone(Result.getOrThrow(optional.encode(event)).data);
    assert.isUndefined(Result.getOrThrow(optional.decode(event)).data);
});

it.effect(
    'hands each event type its decoded data and extensions',
    Effect.fnUntraced(function* () {
        const handle = catalog.handle({ 'order.placed': ({ data, extensions }) => Effect.succeed(`${extensions.partitionkey}:${data.sku}:${data.quantity + 2}`), 'order.cancelled': ({ data }) => Effect.succeed(`cancelled:${data.reason}`) });
        const placement = CloudEvent.make({ type: 'order.placed', id: 'order-17', source: '/orders', data: Option.some({ quantity: '3', sku: 'SKU-39' }), extensions: { partitionkey: 'region-7' } });
        const cancellation = CloudEvent.make({ type: 'order.cancelled', id: 'order-18', source: '/orders', data: Option.some({ reason: 'out of stock' }) });
        assert.strictEqual(yield* handle(placement), 'region-7:SKU-39:5');
        assert.strictEqual(yield* handle(cancellation), 'cancelled:out of stock');
    }),
);

it.effect.each([
    { type: 'order.unknown', data: { reason: 'out of stock' }, reason: 'UnknownEventType', subject: 'order.unknown' },
    { type: 'order.cancelled', data: { reason: '' }, reason: 'Malformed', subject: 'data' },
])(
    'refuses $type with $reason before any handler runs',
    Effect.fnUntraced(function* ({ type, data, reason, subject }) {
        const handle = catalog.handle({ 'order.placed': () => Effect.die('handler ran'), 'order.cancelled': () => Effect.die('handler ran') });
        const error = yield* Effect.flip(handle(CloudEvent.make({ type, id: 'order-19', source: '/orders', data: Option.some(data) })));
        assert.deepStrictEqual([error.reason._tag, error.subject], [reason, subject]);
    }),
);

it('describes the wire form of each event type in JSON Schema', () => {
    const schemas = catalog.jsonSchemas();
    assert.deepStrictEqual(Struct.keys(schemas), ['order.placed', 'order.cancelled']);
    assert.nestedPropertyVal(schemas['order.placed'].schema, 'properties.quantity.type', 'string');
});
