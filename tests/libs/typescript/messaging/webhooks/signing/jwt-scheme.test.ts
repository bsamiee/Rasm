import type { Buffer } from 'node:buffer';
import { createHmac, createSign, generateKeyPairSync, hash, type KeyObject } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { JwtScheme } from '@rasm/webhooks/signing/jwt-scheme';
import { Effect, flow, Layer, Redacted, Schema } from 'effect';
import { Base64, Base64Url, Hex } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { JoseError, Jwks } from 'effect/jose';
import { TestClock } from 'effect/testing';
import { outcome } from '#/outcome';
import { serve } from '#/serve';

// --- [FIXTURES] ------------------------------------------------------------------------

const issuedAt = 1_656_580_312;
const body = '{"message":"hello"}';
const currentSecret = 'sig_current_0123456789abcdef0123456789';
const nextSecret = 'sig_next_0123456789abcdef0123456789abcd';
const google = generateKeyPairSync('rsa', { modulusLength: 2048 });
const plaid = generateKeyPairSync('ec', { namedCurve: 'P-256' });
const services = Layer.merge(layer, FetchHttpClient.layer);

const encode = flow(Schema.encodeSync(Schema.fromJsonString(Schema.Unknown)), Base64Url.encode);
const compact = (header: object, claims: object, signer: (input: string) => Buffer) => {
    const input = `${encode(header)}.${encode(claims)}`;
    return `${input}.${signer(input).toString('base64url')}`;
};
const signWithSecret = (claims: object, secret = currentSecret) => compact({ alg: 'HS256', typ: 'JWT' }, claims, (input) => createHmac('sha256', secret).update(input).digest());
const asymmetric = (alg: string, key: KeyObject, claims: object) => compact({ alg, kid: 'k1', typ: 'JWT' }, claims, (input) => createSign('sha256').update(input).sign({ key, dsaEncoding: 'ieee-p1363' }));
const keySet = (alg: string, key: KeyObject) => Effect.flatMap(Schema.decodeUnknownEffect(Jwks.KeySet)({ keys: [{ ...key.export({ format: 'jwk' }), alg, kid: 'k1' }] }), Jwks.makeLocal);

const answers = Effect.fnUntraced(function* (scheme: JwtScheme, secrets: Parameters<JwtScheme['loadVerifier']>[0], header: string, tokens: readonly string[], requestBody: string = body) {
    const { verify } = yield* scheme.loadVerifier(secrets);
    yield* TestClock.setTime(issuedAt * 1000);
    return yield* Effect.forEach(tokens, (token) => outcome(verify(HttpServerRequest.fromClientRequest(HttpClientRequest.post('https://hooks.test/in', { headers: { [header]: token } }).pipe(HttpClientRequest.bodyText(requestBody, 'application/json'))))));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads the token QStash signs under either of two keys, and refuses it for another body, address, issuer or time (https://upstash.com/docs/qstash/features/security)',
    Effect.fnUntraced(function* () {
        const claims = { iss: 'Upstash', sub: 'https://hooks.test/in', exp: issuedAt + 300, nbf: issuedAt, iat: issuedAt, jti: 'jwt_67kxXD6UBAk7DqU6hzuHMDdXFXfP', body: Base64Url.encodePadded(hash('sha256', body, 'buffer')) };
        const scheme = new JwtScheme({ header: 'upstash-signature', issuer: 'Upstash', subject: 'https://hooks.test/in', digest: { claim: 'body', encoding: { encode: Base64Url.encodePadded, decode: Base64.decodeLenient } } });
        const tokens = [
            signWithSecret(claims),
            signWithSecret(claims, nextSecret),
            signWithSecret(claims, 'sig_other_0123456789abcdef0123456789ab'),
            signWithSecret({ ...claims, sub: 'https://hooks.test/other' }),
            signWithSecret({ ...claims, iss: 'Other' }),
            signWithSecret({ ...claims, exp: issuedAt }),
            signWithSecret({ ...claims, body: 'AAAA' }),
            signWithSecret({ ...claims, body: undefined }),
            'no token',
        ];
        const secrets = [Redacted.make(currentSecret), Redacted.make(nextSecret)] as const;
        assert.deepStrictEqual(yield* answers(scheme, secrets, 'upstash-signature', tokens), ['accepted', 'accepted', 'Mismatch', 'Mismatch', 'Mismatch', 'Mismatch', 'Mismatch', 'Mismatch', 'Unsigned']);
        assert.deepStrictEqual(yield* answers(scheme, secrets, 'upstash-signature', [signWithSecret(claims)], '{"message":"other"}'), ['Mismatch']);
    }, Effect.provide(layer)),
);

it.effect(
    'reads the hour-old token of a Pub/Sub push, and refuses another audience or account (https://cloud.google.com/pubsub/docs/authenticate-push-subscriptions)',
    Effect.fnUntraced(function* () {
        const claims = { aud: 'https://example.com', email: 'push@project.iam.gserviceaccount.com', email_verified: true, exp: issuedAt + 60, iat: issuedAt - 3540, iss: 'https://accounts.google.com', sub: '113774264463038321964' };
        const scheme = new JwtScheme({ algorithms: ['RS256'], issuer: 'https://accounts.google.com', audience: 'https://example.com', claims: { email: 'push@project.iam.gserviceaccount.com', email_verified: true } });
        const pushToken = (changes: object) => `Bearer ${asymmetric('RS256', google.privateKey, { ...claims, ...changes })}`;
        const tokens = [pushToken({}), pushToken({ aud: 'https://other.example' }), pushToken({ email: 'stranger@project.iam.gserviceaccount.com' }), pushToken({ exp: issuedAt - 1 }), `Bearer ${signWithSecret(claims)}`];
        assert.deepStrictEqual(yield* answers(scheme, [yield* keySet('RS256', google.publicKey)], 'authorization', tokens), ['accepted', 'Mismatch', 'Mismatch', 'Mismatch', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect(
    'holds the token of Plaid, which states no end, to the age its endpoint allows (https://plaid.com/docs/api/webhooks/webhook-verification/)',
    Effect.fnUntraced(function* () {
        const scheme = new JwtScheme({ header: 'plaid-verification', algorithms: ['ES256'], digest: { claim: 'request_body_sha256', encoding: Hex } });
        assert.deepStrictEqual(
            yield* answers(
                scheme,
                [yield* keySet('ES256', plaid.publicKey)],
                'plaid-verification',
                [issuedAt, issuedAt - 300, issuedAt - 301, issuedAt + 301, undefined].map((iat) => asymmetric('ES256', plaid.privateKey, { iat, request_body_sha256: hash('sha256', body) })),
            ),
            ['accepted', 'accepted', 'Stale', 'Stale', 'Mismatch'],
        );
    }, Effect.provide(layer)),
);

it.effect(
    'answers 500 while the keys of a sender cannot be read, so the sender tries again',
    Effect.fnUntraced(function* () {
        const unavailable = Jwks.Jwks.of({ resolve: () => Effect.fail(new JoseError.JoseError({ reason: new JoseError.KeySetUnavailable({ description: 'no answer' }) })) });
        const base = yield* serve(Endpoint.make({ scheme: new JwtScheme({}), payload: Schema.Json }).layerReceiver({ path: '/in', secrets: [unavailable], handle: () => Effect.die('unverified delivery reached its handler') }));
        const request = HttpClientRequest.post(new URL('/in', base), { headers: { authorization: `Bearer ${asymmetric('RS256', google.privateKey, { iat: issuedAt })}` } });
        assert.strictEqual((yield* HttpClient.execute(HttpClientRequest.bodyText(request, body, 'application/json'))).status, 500);
    }, Effect.provide(services)),
);

it.effect.each([
    { header: undefined, name: 'authorization', value: /^Bearer ey/v },
    { header: 'upstash-signature', name: 'upstash-signature', value: /^ey/v },
])(
    'delivers under a token its own receiver reads in $name, and refuses a secret under 32 bytes',
    Effect.fnUntraced(function* ({ header, name, value }) {
        const endpoint = Endpoint.make({ scheme: new JwtScheme({ header, issuer: 'orders', digest: { claim: 'body', encoding: Hex } }), payload: Schema.JsonObject });
        const [receiver, { sign }] = yield* Effect.all([endpoint.receiver({ secrets: [Redacted.make(currentSecret)] }), endpoint.scheme.loadSigner([Redacted.make(currentSecret)])]);
        const signedRequest = yield* sign(HttpClientRequest.post('https://hooks.test/in').pipe(HttpClientRequest.bodyText(body, 'application/json')), { nonce: 'msg_1' });
        assert.match(signedRequest.headers[name] ?? '', value);
        const changedRequest = HttpClientRequest.bodyText(signedRequest, '{"message":"other"}', 'application/json');
        assert.deepStrictEqual(yield* Effect.forEach([signedRequest, changedRequest], (request) => outcome(receiver.verify(HttpServerRequest.fromClientRequest(request)))), ['accepted', 'Mismatch']);
        assert.strictEqual(yield* outcome(endpoint.receiver({ secrets: [Redacted.make('short')] })), 'InvalidKey');
    }, Effect.provide(layer)),
);
