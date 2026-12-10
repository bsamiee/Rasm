import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { MessageSignature } from '@rasm/http/message/signature';
import { Duration, Effect, Equal, Function, type Layer, Option, Redacted } from 'effect';
import { type Digest, type Mac, type SecureRandom, Signature } from 'effect/crypto';
import { Headers, HttpClientRequest, HttpClientResponse, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();
const TOLERANCE = Duration.minutes(5);
const RFC_CREATED = 1_618_884_473;

const RFC_RSA_PSS_PUBLIC_PEM = [
    '-----BEGIN PUBLIC KEY-----',
    'MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAr4tmm3r20Wd/PbqvP1s2',
    '+QEtvpuRaV8Yq40gjUR8y2Rjxa6dpG2GXHbPfvMs8ct+Lh1GH45x28Rw3Ry53mm+',
    'oAXjyQ86OnDkZ5N8lYbggD4O3w6M6pAvLkhk95AndTrifbIFPNU8PPMO7OyrFAHq',
    'gDsznjPFmTOtCEcN2Z1FpWgchwuYLPL+Wokqltd11nqqzi+bJ9cvSKADYdUAAN5W',
    'Utzdpiy6LbTgSxP7ociU4Tn0g5I6aDZJ7A8Lzo0KSyZYoA485mqcO0GVAdVw9lq4',
    'aOT9v6d+nb4bnNkQVklLQ3fVAvJm+xdDOp9LCNCN48V2pnDOkFV6+U9nV5oyc6XI',
    '2wIDAQAB',
    '-----END PUBLIC KEY-----',
].join('\n');

const RFC_ECC_P256_PUBLIC_PEM = ['-----BEGIN PUBLIC KEY-----', 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqIVYZVLCrPZHGHjP17CTW0/+D9Lf', 'w0EkjqF7xB4FivAxzic30tMM4GF+hR6Dxh71Z50VGGdldkkDXZCnTNnoXQ==', '-----END PUBLIC KEY-----'].join('\n');

const RFC_ED25519_PUBLIC_PEM = ['-----BEGIN PUBLIC KEY-----', 'MCowBQYDK2VwAyEAJrQLj5P/89iXES9+vFgrIy29clF9CC/oPPsw3c5D0bs=', '-----END PUBLIC KEY-----'].join('\n');

const RFC_ED25519_PRIVATE_PEM = ['-----BEGIN PRIVATE KEY-----', 'MC4CAQAwBQYDK2VwBCIEIJ+DYvh6SEqVTm50DFtMDoQikTmiCqirVv9mWG9qfSnF', '-----END PRIVATE KEY-----'].join('\n');

const RFC_ED25519_JWK = {
    kty: 'OKP',
    crv: 'Ed25519',
    d: 'n4Ni-HpISpVObnQMW0wOhCKROaIKqKtW_2ZYb2p9KcU',
    x: 'JrQLj5P_89iXES9-vFgrIy29clF9CC_oPPsw3c5D0bs',
} as const;

const RFC_SHARED_SECRET_JWK = {
    kty: 'oct',
    k: 'uzvJfB4u3N0Jy4T7NZ75MDVcr8zSTInedJtkgcu46YW4XByzNJjxBdtjUkdJPBtbmHhIDi6pcl8jsasjlTMtDQ',
} as const;

const RFC_REQUEST_VECTORS = [
    {
        name: 'B.2.1',
        scheme: MessageSignature.make({ algorithm: 'rsa-pss-sha512', label: 'sig-b21', components: [], contentDigest: false }),
        key: { keyid: 'test-key-rsa-pss', key: Redacted.make(RFC_RSA_PSS_PUBLIC_PEM) },
        headers: {
            'signature-input': 'sig-b21=();created=1618884473;keyid="test-key-rsa-pss";nonce="b3k2pp5k7z-50gnwp.yemd"',
            signature:
                'sig-b21=:d2pmTvmbncD3xQm8E9ZV2828BjQWGgiwAaw5bAkgibUopemLJcWDy/lkbbHAve4cRAtx31Iq786U7it++wgGxbtRxf8Udx7zFZsckzXaJMkA7ChG52eSkFxykJeNqsrWH5S+oxNFlD4dzVuwe8DhTSja8xxbR/Z2cOGdCbzR72rgFWhzx2VjBqJzsPLMIQKhO4DGezXehhWwE56YCE+O6c0mKZsfxVrogUvA4HELjVKWmAvtl6UnCh8jYzuVG5WSb/QEVPnP5TmcAnLH1g+s++v6d4s8m0gCw1fV5/SITLq9mhho8K3+7EPYTU8IU1bLhdxO5Nyt8C8ssinQ98Xw9Q==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-key-rsa-pss', nonce: 'b3k2pp5k7z-50gnwp.yemd' },
    },
    {
        name: 'B.2.2',
        scheme: MessageSignature.make({
            algorithm: 'rsa-pss-sha512',
            label: 'sig-b22',
            components: ['@authority', 'content-digest', { name: '@query-param', parameters: { name: 'Pet' } }],
            contentDigest: 'sha-512',
            tag: 'header-example',
        }),
        key: { keyid: 'test-key-rsa-pss', key: Redacted.make(RFC_RSA_PSS_PUBLIC_PEM) },
        headers: {
            'signature-input': 'sig-b22=("@authority" "content-digest" "@query-param";name="Pet");created=1618884473;keyid="test-key-rsa-pss";tag="header-example"',
            signature:
                'sig-b22=:LjbtqUbfmvjj5C5kr1Ugj4PmLYvx9wVjZvD9GsTT4F7GrcQEdJzgI9qHxICagShLRiLMlAJjtq6N4CDfKtjvuJyE5qH7KT8UCMkSowOB4+ECxCmT8rtAmj/0PIXxi0A0nxKyB09RNrCQibbUjsLS/2YyFYXEu4TRJQzRw1rLEuEfY17SARYhpTlaqwZVtR8NV7+4UKkjqpcAoFqWFQh62s7Cl+H2fjBSpqfZUJcsIk4N6wiKYd4je2U/lankenQ99PZfB4jY3I5rSV2DSBVkSFsURIjYErOs0tFTQosMTAoxk//0RoKUqiYY8Bh0aaUEb0rQl3/XaVe4bXTugEjHSw==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-key-rsa-pss', tag: 'header-example' },
    },
    {
        name: 'B.2.3',
        scheme: MessageSignature.make({
            algorithm: 'rsa-pss-sha512',
            label: 'sig-b23',
            components: ['date', '@method', '@path', '@query', '@authority', 'content-type', 'content-digest', 'content-length'],
            contentDigest: 'sha-512',
        }),
        key: { keyid: 'test-key-rsa-pss', key: Redacted.make(RFC_RSA_PSS_PUBLIC_PEM) },
        headers: {
            'signature-input': 'sig-b23=("date" "@method" "@path" "@query" "@authority" "content-type" "content-digest" "content-length");created=1618884473;keyid="test-key-rsa-pss"',
            signature:
                'sig-b23=:bbN8oArOxYoyylQQUU6QYwrTuaxLwjAC9fbY2F6SVWvh0yBiMIRGOnMYwZ/5MR6fb0Kh1rIRASVxFkeGt683+qRpRRU5p2voTp768ZrCUb38K0fUxN0O0iC59DzYx8DFll5GmydPxSmme9v6ULbMFkl+V5B1TP/yPViV7KsLNmvKiLJH1pFkh/aYA2HXXZzNBXmIkoQoLd7YfW91kE9o/CCoC1xMy7JA1ipwvKvfrs65ldmlu9bpG6A9BmzhuzF8Eim5f8ui9eH8LZH896+QIF61ka39VBrohr9iyMUJpvRX2Zbhl5ZJzSRxpJyoEZAFL2FUo5fTIztsDZKEgM4cUA==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-key-rsa-pss' },
    },
    {
        name: 'B.2.5',
        scheme: MessageSignature.make({
            algorithm: 'hmac-sha256',
            label: 'sig-b25',
            components: ['date', '@authority', 'content-type'],
            contentDigest: false,
        }),
        key: { keyid: 'test-shared-secret', key: RFC_SHARED_SECRET_JWK },
        headers: {
            'signature-input': 'sig-b25=("date" "@authority" "content-type");created=1618884473;keyid="test-shared-secret"',
            signature: 'sig-b25=:pxcQw6G3AjtMBQjwo8XzkZf/bws5LelbaMk5rGIGtE8=:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-shared-secret' },
    },
    {
        name: 'B.2.6',
        scheme: MessageSignature.make({
            algorithm: 'ed25519',
            label: 'sig-b26',
            components: ['date', '@method', '@path', '@authority', 'content-type', 'content-length'],
            contentDigest: false,
        }),
        key: { keyid: 'test-key-ed25519', key: Redacted.make(RFC_ED25519_PUBLIC_PEM) },
        headers: {
            'signature-input': 'sig-b26=("date" "@method" "@path" "@authority" "content-type" "content-length");created=1618884473;keyid="test-key-ed25519"',
            signature: 'sig-b26=:wqcAqbmYJ2ji2glfAMaRy4gruYYnx2nEFN2HN6jrnDnQCK1u02Gb04v9EDgwUPiu4A0w6vuQv5lIp5WPpBKRCw==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-key-ed25519' },
    },
] as const;

const ASYMMETRIC_ALGORITHMS = [
    { algorithm: 'ed25519', spec: Signature.ed25519 },
    { algorithm: 'ecdsa-p256-sha256', spec: Signature.ecdsaP256 },
    { algorithm: 'ecdsa-p384-sha384', spec: Signature.ecdsaP384 },
    { algorithm: 'rsa-pss-sha512', spec: Signature.rsaPssSha512 },
    { algorithm: 'rsa-v1_5-sha256', spec: Signature.rsaPkcs1v15Sha256 },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const rfcRequest = (extra: Record<string, string> = {}) =>
    HttpClientRequest.post('https://example.com/foo?param=Value&Pet=dog').pipe(
        HttpClientRequest.setHeaders({
            host: 'example.com',
            date: 'Tue, 20 Apr 2021 02:07:55 GMT',
            'content-type': 'application/json',
            'content-digest': 'sha-512=:WZDPaVn/7XgHaAy8pmojAkGWoRx2UFChF41A2svX+TaPm+AbwAgBWnrIiYllu7BNNyealdVLvRwEmTHWXvJwew==:',
            'content-length': '18',
            ...extra,
        }),
        HttpClientRequest.bodyUint8Array(ENCODER.encode('{"hello": "world"}'), 'application/json'),
    );

const outcome = (signature: MessageSignature, keys: Parameters<MessageSignature['verify']>[0], message: Parameters<MessageSignature['verify']>[1]) =>
    signature.verify(keys, message, TOLERANCE).pipe(Effect.unwrapReason('HttpSecurityError'), Effect.match({ onSuccess: Function.constant('verified'), onFailure: ({ _tag }) => _tag }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const messageSignatures = (crypto: Layer.Layer<Mac.Mac | Signature.Signature | Digest.Digest | SecureRandom.SecureRandom>) => {
    it.effect.each(RFC_REQUEST_VECTORS)(
        'verifies the published RFC 9421 Appendix $name request signature',
        Effect.fnUntraced(function* ({ scheme, key, headers, parameters }) {
            yield* TestClock.setTime(RFC_CREATED * 1000);
            const verifying = yield* scheme.loadKey(key);
            const verified = yield* scheme.verify([verifying], HttpServerRequest.fromClientRequest(rfcRequest(headers)), TOLERANCE);
            assert.strictEqual(verified.label, scheme.label);
            assert.deepStrictEqual(verified.parameters, parameters);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'verifies the published RFC 9421 Appendix B.2.4 response signature',
        Effect.fnUntraced(function* () {
            yield* TestClock.setTime(RFC_CREATED * 1000);
            const b24 = MessageSignature.make({
                algorithm: 'ecdsa-p256-sha256',
                label: 'sig-b24',
                components: ['@status', 'content-type', 'content-digest', 'content-length'],
                contentDigest: 'sha-512',
            });
            const eccPub = yield* b24.loadKey({ keyid: 'test-key-ecc-p256', key: Redacted.make(RFC_ECC_P256_PUBLIC_PEM) });
            const rfcResponse = HttpClientResponse.fromWeb(
                HttpClientRequest.post('https://example.com/foo?param=Value&Pet=dog'),
                new Response('{"message": "good dog"}', {
                    status: 200,
                    headers: {
                        date: 'Tue, 20 Apr 2021 02:07:56 GMT',
                        'content-type': 'application/json',
                        'content-digest': 'sha-512=:mEWXIS7MaLRuGgxOBdODa3xqM1XdEvxoYhvlCFJ41QJgJc4GTsPp29l5oGX69wWdXymyU0rjJuahq4l5aGgfLQ==:',
                        'content-length': '23',
                        'signature-input': 'sig-b24=("@status" "content-type" "content-digest" "content-length");created=1618884473;keyid="test-key-ecc-p256"',
                        signature: 'sig-b24=:wNmSUAhwb5LxtOtOpNa6W5xj067m5hFrj0XQ4fvpaCLx0NKocgPquLgyahnzDnDAUy5eCdlYUEkLIj+32oiasw==:',
                    },
                }),
            );
            const v24 = yield* b24.verify([eccPub], rfcResponse, TOLERANCE);
            assert.strictEqual(v24.label, 'sig-b24');
            assert.deepStrictEqual(v24.parameters, { created: RFC_CREATED, keyid: 'test-key-ecc-p256' });
        }, Effect.provide(crypto)),
    );

    it.effect(
        'imports the RFC Ed25519 private PEM and JWK for interoperable signing',
        Effect.fnUntraced(function* () {
            yield* TestClock.setTime(RFC_CREATED * 1000);
            const scheme = MessageSignature.make({
                algorithm: 'ed25519',
                label: 'sig-b26',
                components: ['date', '@method', '@path', '@authority', 'content-type', 'content-length'],
                contentDigest: false,
            });
            const [pemKey, jwkKey] = yield* Effect.all([scheme.loadKey({ keyid: 'test-key-ed25519', key: Redacted.make(RFC_ED25519_PRIVATE_PEM) }), scheme.loadKey({ keyid: 'test-key-ed25519', key: RFC_ED25519_JWK })]);
            assertTrue(pemKey._tag === 'Signing');
            const signed = yield* scheme.sign([pemKey], rfcRequest());
            assert.strictEqual(Option.getOrThrow(Headers.get(signed.headers, 'signature-input')), 'sig-b26=("date" "@method" "@path" "@authority" "content-type" "content-length");created=1618884473;alg="ed25519";keyid="test-key-ed25519"');
            assert.strictEqual(Option.getOrThrow(Headers.get(signed.headers, 'signature')), 'sig-b26=:JHzKkAhEs9WMh8uKzKV8iLyuQDKUQw8lMPFiBS2TBuKQlx6Mi35F+sW10YKsRbxNH+iz6avUM8k6ztMb0hMGBQ==:');
            assert.strictEqual(yield* outcome(scheme, [jwkKey], HttpServerRequest.fromClientRequest(signed)), 'verified');
        }, Effect.provide(crypto)),
    );

    it.effect.each(ASYMMETRIC_ALGORITHMS)(
        'signs and verifies $algorithm using generated asymmetric keys',
        Effect.fnUntraced(function* ({ algorithm, spec }) {
            const signer = yield* Signature.Signature;
            const pair = yield* signer.generateKeyPair(spec);
            const scheme = MessageSignature.make({ algorithm });
            const [signing, verifying] = yield* Effect.all([scheme.loadKey({ keyid: 'k1', key: pair.privateKey }), scheme.loadKey({ keyid: 'k1', key: pair.publicKey })]);
            const signed = yield* scheme.sign([signing], rfcRequest());
            assert.strictEqual(Option.getOrThrow(Headers.get(signed.headers, 'content-digest')), 'sha-256=:X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE=:');
            assert.strictEqual(yield* outcome(scheme, [verifying], HttpServerRequest.fromClientRequest(signed)), 'verified');
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs with label, tag, nonce and expiration from a redacted HMAC secret',
        Effect.fnUntraced(function* () {
            yield* TestClock.setTime(RFC_CREATED * 1000);
            const scheme = MessageSignature.make({ algorithm: 'hmac-sha256', label: 'app', tag: 'v1', expires: Duration.minutes(2) });
            const key = yield* scheme.loadKey({ keyid: 'hm-1', key: Redacted.make('rfc9421-shared-secret') });
            assertTrue(key._tag === 'Signing');
            const signed = yield* scheme.sign([key], rfcRequest(), { nonce: 'n-1' });
            const verified = yield* scheme.verify([key], HttpServerRequest.fromClientRequest(signed), TOLERANCE);
            assert.strictEqual(verified.label, 'app');
            assert.deepStrictEqual(verified.parameters, { created: RFC_CREATED, expires: RFC_CREATED + 120, alg: 'hmac-sha256', keyid: 'hm-1', tag: 'v1', nonce: 'n-1' });
            assert.strictEqual(yield* outcome(MessageSignature.make({ algorithm: 'hmac-sha256', label: 'app', tag: 'v2' }), [key], HttpServerRequest.fromClientRequest(signed)), 'Mismatch');
            assert.strictEqual(yield* outcome(MessageSignature.make({ algorithm: 'hmac-sha256', label: 'other' }), [key], HttpServerRequest.fromClientRequest(signed)), 'Unsigned');
        }, Effect.provide(crypto)),
    );

    it.effect(
        'rotates Ed25519 keys, verifies with either public key, and reports verified stale candidates before non-matching keys',
        Effect.fnUntraced(function* () {
            yield* TestClock.setTime(RFC_CREATED * 1000);
            const signer = yield* Signature.Signature;
            const [ed1, ed2] = yield* Effect.all([signer.generateKeyPair(Signature.ed25519), signer.generateKeyPair(Signature.ed25519)]);
            const rotating = MessageSignature.make({ algorithm: 'ed25519', label: 'rot' });
            const [sign1, sign2, pub1, pub2] = yield* Effect.all([rotating.loadKey({ keyid: 'k1', key: ed1.privateKey }), rotating.loadKey({ keyid: 'k2', key: ed2.privateKey }), rotating.loadKey({ keyid: 'k1', key: ed1.publicKey }), rotating.loadKey({ keyid: 'k2', key: ed2.publicKey })]);
            const signed = yield* rotating.sign([sign1, sign2], rfcRequest());
            const v1 = yield* rotating.verify([pub1], HttpServerRequest.fromClientRequest(signed), TOLERANCE);
            const v2 = yield* rotating.verify([pub2], HttpServerRequest.fromClientRequest(signed), TOLERANCE);
            assert.deepStrictEqual([v1.label, v1.parameters.keyid, v2.label, v2.parameters.keyid], ['rot_1', 'k1', 'rot_2', 'k2']);
            yield* TestClock.adjust('8 minutes');
            assert.strictEqual(yield* outcome(rotating, [pub1], HttpServerRequest.fromClientRequest(signed)), 'Stale');
            assert.isTrue(Equal.equals(MessageSignature.make({ algorithm: 'ed25519', label: 'rot' }), rotating));
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { label: 'modified body', modify: HttpClientRequest.bodyUint8Array(ENCODER.encode('{"hello": "moon"}'), 'application/json'), expected: 'Mismatch' },
        { label: 'modified URL', modify: HttpClientRequest.setUrl('https://other.example/foo?param=Value&Pet=dog'), expected: 'Mismatch' },
        { label: 'missing signature', modify: HttpClientRequest.removeHeader('signature'), expected: 'Unsigned' },
    ])(
        'rejects a request with $label as $expected',
        Effect.fnUntraced(function* ({ modify, expected }) {
            const signer = yield* Signature.Signature;
            const pair = yield* signer.generateKeyPair(Signature.ed25519);
            const scheme = MessageSignature.make({ algorithm: 'ed25519' });
            const [signing, verifying] = yield* Effect.all([scheme.loadKey(pair.privateKey), scheme.loadKey(pair.publicKey)]);
            const signed = yield* scheme.sign([signing], rfcRequest());
            assert.strictEqual(yield* outcome(scheme, [verifying], HttpServerRequest.fromClientRequest(signed)), 'verified');
            assert.strictEqual(yield* outcome(scheme, [verifying], HttpServerRequest.fromClientRequest(modify(signed))), expected);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs a response covering the originating request method and authority',
        Effect.fnUntraced(function* () {
            const signer = yield* Signature.Signature;
            const pair = yield* signer.generateKeyPair(Signature.ed25519);
            const scheme = MessageSignature.make({
                algorithm: 'ed25519',
                components: ['@status', { name: '@method', parameters: { req: true } }, { name: '@authority', parameters: { req: true } }],
            });
            const [signing, verifying] = yield* Effect.all([scheme.loadKey(pair.privateKey), scheme.loadKey(pair.publicKey)]);
            const request = rfcRequest();
            const response = yield* scheme.sign([signing], HttpServerResponse.text('accepted', { status: 202 }), { request: HttpServerRequest.fromClientRequest(request) });
            const clientResponse = HttpClientResponse.fromWeb(request, HttpServerResponse.toWeb(response));
            assert.strictEqual(yield* outcome(scheme, [verifying], clientResponse), 'verified');
        }, Effect.provide(crypto)),
    );

    it.effect(
        'rejects a key of a different signature algorithm',
        Effect.fnUntraced(function* () {
            const signer = yield* Signature.Signature;
            const pair = yield* signer.generateKeyPair(Signature.ecdsaP256);
            const error = yield* Effect.flip(MessageSignature.make({ algorithm: 'ed25519' }).loadKey(pair.publicKey));
            assert.strictEqual(error._tag, 'CryptoError');
            assert.strictEqual(error.reason._tag, 'InvalidKey');
        }, Effect.provide(crypto)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { messageSignatures };
