import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Sender } from '@rasm/webhooks/sender';
import { Effect, Option, Redacted, Schema, Struct } from 'effect';
import { Headers, HttpClientRequest } from 'effect/http';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url } = DeliveryFixture;
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));
const decodeStructured = Schema.decodeUnknownEffect(
    Schema.fromJsonString(Schema.Struct({ specversion: Schema.Literal('1.0'), id: Schema.String, source: Schema.String, type: Schema.String, time: Schema.optionalKey(Schema.String), data: Schema.optionalKey(Schema.Json), data_base64: Schema.optionalKey(Schema.String) })),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'round-trips a binary CloudEvent through the structured JSON format data_base64 member',
    Effect.fnUntraced(function* () {
        const wire = yield* encodeJson({ specversion: '1.0', id: 'ce-bin', source: 'https://events.example/orders', type: 'com.example.binary', datacontenttype: 'application/octet-stream', data_base64: 'AQIDBA==' });
        const decoded = yield* CloudEvents.decode(Fixture.encoder.encode(wire));
        assert.deepStrictEqual(decoded.data, Option.some(Uint8Array.from([1, 2, 3, 4])));
        const parsed = yield* decodeStructured(new TextDecoder().decode(yield* CloudEvents.encode(decoded)));
        assert.deepStrictEqual(Struct.pick(parsed, ['id', 'source', 'type', 'data_base64']), { id: 'ce-bin', source: 'https://events.example/orders', type: 'com.example.binary', data_base64: 'AQIDBA==' });
    }),
);

it.effect(
    'omits null CloudEvents optional attributes and rejects two data representations',
    Effect.fnUntraced(function* () {
        const base = { specversion: '1.0', id: 'ce-null', source: 'https://events.example', type: 'com.example.event' };
        const withNulls = yield* CloudEvents.decode(Fixture.encoder.encode(yield* encodeJson({ ...base, datacontenttype: null, dataschema: null, subject: null, time: null })));
        const bare = yield* CloudEvents.decode(Fixture.encoder.encode(yield* encodeJson(base)));
        assert.deepStrictEqual(withNulls, bare);
        const error = yield* CloudEvents.decode(Fixture.encoder.encode(yield* encodeJson({ ...base, data: { ok: true }, data_base64: 'AQID' }))).pipe(Effect.flip);
        assert.strictEqual(error._tag, 'SchemaError');
    }),
);

it.effect(
    'emits a CloudEvents webhook request in HTTP structured mode with the JSON event format',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [Redacted.make('ce-token')], egress: Egress.permissive });
        const wire = { specversion: '1.0', id: 'ce-2', source: 'https://events.example/orders', type: 'com.example.order.shipped', time: '2026-01-01T00:00:00.000Z', data: { tracking: 'TRK-1' } };
        const event = yield* Schema.decodeEffect(CloudEvents.payload)(wire);
        const request = yield* sender.buildRequest(url, { event });
        const body = yield* HttpClientRequest.toWeb(request).pipe(Effect.flatMap((web) => Effect.promise(() => web.text())));
        assert.match(Option.getOrThrow(Headers.get(request.headers, 'content-type')), /^application\/cloudevents\+json(?:;|$)/v);
        const parsed = yield* decodeStructured(body);
        assert.deepStrictEqual(Struct.pick(parsed, ['id', 'source', 'type', 'time', 'data']), Struct.pick(wire, ['id', 'source', 'type', 'time', 'data']));
    }, Effect.provide(layer)),
);
