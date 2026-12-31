import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { HeaderScheme } from '@rasm/webhooks/signing/header-scheme';
import { DateTime, Effect, Layer, Number, Redacted, Ref, Schema } from 'effect';
import { FetchHttpClient, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { outcome } from '#/outcome';

// --- [TYPES] ---------------------------------------------------------------------------

const payload = Schema.Struct({ at: Schema.DateTimeUtcFromString, attempts: Schema.Int });

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const orders = Endpoint.make({ scheme: HeaderScheme.standard, payload });
const secrets = [Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw')] as const;
const services = Layer.merge(layer, FetchHttpClient.layer);

const opening = <const A extends number | string, E>(setting: string, refusals: readonly A[], acceptance: A, open: (value: A) => Effect.Effect<unknown, E, Layer.Success<typeof services>>) => ({
    setting,
    answers: Effect.forEach([...refusals, acceptance], (value) => outcome(open(value))),
    expected: [...refusals.map(() => 'IllegalArgumentError'), 'accepted'],
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { contentType: 'application/json; charset=utf-8', incomingBody: '\uFEFF{"at":"2024-03-01T09:08:07Z", "attempts":2}', outgoingBody: '{"at":"2024-03-01T09:08:07.000Z","attempts":2}' },
    { contentType: 'application/x-www-form-urlencoded', incomingBody: 'at=2024-03-01T09%3A08%3A07Z&attempts=2', outgoingBody: 'at=2024-03-01T09%3A08%3A07.000Z&attempts=2' },
])(
    'reads one typed event from $contentType and writes it back',
    Effect.fnUntraced(function* ({ contentType, incomingBody, outgoingBody }) {
        const { codec } = Endpoint.make({ scheme: HeaderScheme.standard, payload, contentType });
        const event = yield* Schema.decodeEffect(codec)(encoder.encode(incomingBody));
        assert.deepStrictEqual(event, { at: DateTime.makeUnsafe('2024-03-01T09:08:07Z'), attempts: 2 });
        assert.deepStrictEqual(yield* Schema.encodeEffect(codec)(event), encoder.encode(outgoingBody));
    }),
);

it.effect(
    'refuses a string holding a byte that is no UTF-8',
    Effect.fnUntraced(function* () {
        const { codec } = Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.String });
        const failure = yield* Effect.flip(Schema.decodeEffect(codec)(Uint8Array.of(0x22, 0xff, 0x22)));
        assert.include(failure.message, 'byte sequence');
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
    opening('timeout', ['0 millis'], '1 millis', (timeout) => orders.sender({ secrets, timeout })),
    opening('origin', ['.', 'https://a.example'], 'a.example', (origin) => orders.sender({ secrets, origin })),
    opening('allowed origin', ['.', 'https://a.example'], 'a.example', (origin) => orders.receiver({ secrets, abuseProtection: { allowedOrigins: [origin] } })),
    opening('allowed rate', [-1, 0, 1.5, Infinity], 1, (allowedRate) => orders.receiver({ secrets, abuseProtection: { allowedOrigins: '*', allowedRate } })),
])(
    'refuses a $setting that could never work, and takes the nearest that does',
    Effect.fnUntraced(function* ({ answers, expected }) {
        assert.deepStrictEqual(yield* answers, expected);
    }, Effect.provide(services)),
);

it.effect(
    'reads a secret from its source once, when the receiver opens',
    Effect.fnUntraced(function* () {
        const reads = yield* Ref.make(0);
        const receiver = yield* orders.receiver({ secrets: Effect.as(Ref.update(reads, Number.increment), secrets) });
        const { sign } = yield* orders.scheme.loadSigner(secrets);
        const signedRequest = yield* sign(HttpClientRequest.post('https://hooks.test/in').pipe(HttpClientRequest.bodyText('{"at":"2024-03-01T09:08:07Z","attempts":2}', 'application/json')), { nonce: 'msg_1' });
        const answers = yield* Effect.replicateEffect(outcome(receiver.verify(HttpServerRequest.fromClientRequest(signedRequest))), 2);
        assert.deepStrictEqual([answers, yield* Ref.get(reads)], [['accepted', 'accepted'], 1]);
    }, Effect.provide(services)),
);
