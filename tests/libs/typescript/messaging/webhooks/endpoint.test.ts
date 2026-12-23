import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { ByteSize, Duration, Effect, Option, Schema, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { header: 'application/json; charset=utf-8', expected: true },
    { header: 'Application/JSON', expected: true },
    { header: 'text/plain', expected: false },
    { header: 'not a media type', expected: false },
])('matches media type $header by essence as $expected', ({ header, expected }) => {
    const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json });
    assert.strictEqual(endpoint.matchesContentType(header), expected);
});

it.each([
    { event: { id: 'evt-1', type: 'order.created' }, id: Option.some('evt-1'), type: Option.some('order.created') },
    { event: { id: '', type: '' }, id: Option.none(), type: Option.none() },
])('reads delivery id $id and event type $type from $event', ({ event, id, type }) => {
    const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Struct({ id: Schema.String, type: Schema.String }), deliveryId: Struct.get('id'), eventType: Struct.get('type') });
    assert.deepStrictEqual([endpoint.deliveryIdOf(event), endpoint.eventTypeOf(event)], [id, type]);
});

it.effect(
    'reads typed JSON behind a byte order mark and writes canonical UTF-8 without the mark',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Struct({ count: Schema.FiniteFromString, sku: Schema.NonEmptyString }) });
        assert.deepStrictEqual(yield* endpoint.decode(encoder.encode('\uFEFF{"count":"007","sku":"piñón"}')), { count: 7, sku: 'piñón' });
        assert.deepStrictEqual(yield* endpoint.encode({ count: -12, sku: 'a😀' }), encoder.encode('{"count":"-12","sku":"a😀"}'));
    }),
);

it.effect(
    'refuses a JSON string holding an invalid UTF-8 byte',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json });
        const failure = yield* Effect.flip(endpoint.decode(Uint8Array.from([0x22, 0xff, 0x22])));
        assert.include(failure.message, 'UTF-8 byte sequence');
    }),
);

it.effect(
    'generates version 7 UUID delivery ids under its prefix',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json, idPrefix: 'evt_' });
        assert.match(yield* endpoint.generateId(), /^evt_[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/v);
    }, Effect.provide(layer)),
);

it('derives an endpoint with new settings, keeping the rest and the original', () => {
    const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json, idPrefix: 'evt_', maxBodySize: '64 B' });
    assert.deepStrictEqual(
        [endpoint.with({ tolerance: Duration.minutes(10) }), endpoint].map(({ idPrefix, tolerance, maxBodySize }) => ({ idPrefix, tolerance, maxBodySize })),
        [
            { idPrefix: 'evt_', tolerance: Duration.minutes(10), maxBodySize: ByteSize.bytes(64) },
            { idPrefix: 'evt_', tolerance: Duration.minutes(5), maxBodySize: ByteSize.bytes(64) },
        ],
    );
});

it.each([
    { label: 'negative tolerance', invalid: { tolerance: Duration.millis(-1) } },
    { label: 'invalid media type', invalid: { contentType: 'application' } },
])('rejects Endpoint construction with $label', ({ invalid }) => {
    assert.throws(() => {
        Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json, ...invalid });
    }, Schema.SchemaError);
});
