import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { HeaderScheme } from '@rasm/webhooks/signing/header-scheme';
import { DateTime, type Duration, Effect, Layer, Number, Redacted, Ref, Schema } from 'effect';
import { FetchHttpClient, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { outcome } from '#/outcome';

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const payload = Schema.Struct({ at: Schema.DateTimeUtcFromString, attempts: Schema.Int });
const orders = Endpoint.make({ scheme: HeaderScheme.standard, payload });
const secrets = [Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw')] as const;
const services = Layer.merge(layer, FetchHttpClient.layer);

const opened = <A, E>(open: Effect.Effect<A, E, Layer.Success<typeof services>>) => Effect.provide(outcome(open), services);
const bounded = (timeout: Duration.Input) => opened(orders.sender({ secrets, timeout }));
const named = (origin: string) => opened(orders.sender({ secrets, origin }));
const admitting = (origin: string) => opened(orders.receiver({ secrets, abuseProtection: { allowedOrigins: [origin] } }));
const rated = (allowedRate: number) => opened(orders.receiver({ secrets, abuseProtection: { allowedOrigins: '*', allowedRate } }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { contentType: 'application/json; charset=utf-8', received: '\uFEFF{"at":"2024-03-01T09:08:07Z", "attempts":2}', written: '{"at":"2024-03-01T09:08:07.000Z","attempts":2}' },
    { contentType: 'application/x-www-form-urlencoded', received: 'at=2024-03-01T09%3A08%3A07Z&attempts=2', written: 'at=2024-03-01T09%3A08%3A07.000Z&attempts=2' },
])(
    'reads one typed event from $contentType and writes it back',
    Effect.fnUntraced(function* ({ contentType, received, written }) {
        const codec = Endpoint.make({ scheme: HeaderScheme.standard, payload, contentType }).codec();
        const event = yield* Schema.decodeEffect(codec)(encoder.encode(received));
        assert.deepStrictEqual(event, { at: DateTime.makeUnsafe('2024-03-01T09:08:07Z'), attempts: 2 });
        assert.deepStrictEqual(yield* Schema.encodeEffect(codec)(event), encoder.encode(written));
    }),
);

it.each([
    { setting: { contentType: 'json' }, message: /json/v },
    { setting: { tolerance: '-1 millis' }, message: /tolerance/v },
] as const)('refuses $setting, under which it could take no delivery', ({ setting, message }) => {
    assert.throws(() => {
        Endpoint.make({ scheme: HeaderScheme.standard, payload, ...setting });
    }, message);
});

it.effect.each([
    { setting: 'timeout', refused: ['0 millis' as const].map(bounded), taken: bounded('1 millis') },
    { setting: 'origin', refused: ['.', 'https://a.example'].map(named), taken: named('a.example') },
    { setting: 'allowed origin', refused: ['.', 'https://a.example'].map(admitting), taken: admitting('a.example') },
    { setting: 'allowed rate', refused: [-1, 0, 1.5, Infinity].map(rated), taken: rated(1) },
])(
    'refuses a $setting that could never work, and takes the nearest that does',
    Effect.fnUntraced(function* ({ refused, taken }) {
        assert.deepStrictEqual([...(yield* Effect.all(refused)), yield* taken], [...refused.map(() => 'IllegalArgumentError'), 'accepted']);
    }),
);

it.effect(
    'reads a secret from its source once, when the receiver opens',
    Effect.fnUntraced(function* () {
        const reads = yield* Ref.make(0);
        const receiver = yield* orders.receiver({ secrets: Effect.as(Ref.update(reads, Number.increment), secrets) });
        const { sign } = yield* orders.scheme.loadSigner(secrets);
        const signed = yield* sign(HttpClientRequest.post('https://hooks.test/in').pipe(HttpClientRequest.bodyText('{"at":"2024-03-01T09:08:07Z","attempts":2}', 'application/json')), { nonce: 'msg_1' });
        const answers = yield* Effect.replicateEffect(outcome(receiver.verify(HttpServerRequest.fromClientRequest(signed))), 2);
        assert.deepStrictEqual([answers, yield* Ref.get(reads)], [['accepted', 'accepted'], 1]);
    }, Effect.provide(services)),
);

it.effect(
    'refuses a string holding a byte that is no UTF-8',
    Effect.fnUntraced(function* () {
        const codec = Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.String }).codec();
        const failure = yield* Effect.flip(Schema.decodeEffect(codec)(Uint8Array.of(0x22, 0xff, 0x22)));
        assert.include(failure.message, 'byte sequence');
    }),
);
