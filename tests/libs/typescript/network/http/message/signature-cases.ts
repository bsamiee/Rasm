import { assert, layer } from '@effect/vitest';
import { HttpError } from '@rasm/http/errors';
import { MessageSignature } from '@rasm/http/message/signature';
import { Duration, Effect, flow, Layer, Number, type Record, Redacted, Ref, Schema } from 'effect';
import { Digest, Mac, type Signature } from 'effect/crypto';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const RFC_CREATED = 1_618_884_473;
const BODY = new TextEncoder().encode('{"hello": "world"}');
const RFC_REQUEST = HttpClientRequest.post('https://example.com/foo?param=Value&Pet=dog').pipe(
    HttpClientRequest.setHeaders({ host: 'example.com', date: 'Tue, 20 Apr 2021 02:07:55 GMT', 'content-digest': 'sha-512=:WZDPaVn/7XgHaAy8pmojAkGWoRx2UFChF41A2svX+TaPm+AbwAgBWnrIiYllu7BNNyealdVLvRwEmTHWXvJwew==:' }),
    HttpClientRequest.bodyUint8Array(BODY, 'application/json'),
);

const RSA_PSS_PUBLIC_KEY = {
    keyid: 'test-key-rsa-pss',
    key: Redacted.make(
        '-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAr4tmm3r20Wd/PbqvP1s2+QEtvpuRaV8Yq40gjUR8y2Rjxa6dpG2GXHbPfvMs8ct+Lh1GH45x28Rw3Ry53mm+oAXjyQ86OnDkZ5N8lYbggD4O3w6M6pAvLkhk95AndTrifbIFPNU8PPMO7OyrFAHqgDsznjPFmTOtCEcN2Z1FpWgchwuYLPL+Wokqltd11nqqzi+bJ9cvSKADYdUAAN5WUtzdpiy6LbTgSxP7ociU4Tn0g5I6aDZJ7A8Lzo0KSyZYoA485mqcO0GVAdVw9lq4aOT9v6d+nb4bnNkQVklLQ3fVAvJm+xdDOp9LCNCN48V2pnDOkFV6+U9nV5oyc6XI2wIDAQAB\n-----END PUBLIC KEY-----',
    ),
};
const ECC_P256_PUBLIC_PEM = Redacted.make('-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqIVYZVLCrPZHGHjP17CTW0/+D9Lfw0EkjqF7xB4FivAxzic30tMM4GF+hR6Dxh71Z50VGGdldkkDXZCnTNnoXQ==\n-----END PUBLIC KEY-----');
const ED25519_PUBLIC_PEM = Redacted.make('-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAJrQLj5P/89iXES9+vFgrIy29clF9CC/oPPsw3c5D0bs=\n-----END PUBLIC KEY-----');
const ED25519_PRIVATE_PEM = Redacted.make('-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIJ+DYvh6SEqVTm50DFtMDoQikTmiCqirVv9mWG9qfSnF\n-----END PRIVATE KEY-----');
const ED25519_PRIVATE_JWK = { kty: 'OKP', crv: 'Ed25519', d: 'n4Ni-HpISpVObnQMW0wOhCKROaIKqKtW_2ZYb2p9KcU', x: 'JrQLj5P_89iXES9-vFgrIy29clF9CC_oPPsw3c5D0bs' } as const;

const ED25519 = MessageSignature.make({ algorithm: 'ed25519', label: 'sig-b26', components: ['date', '@method', '@path', '@authority', 'content-type', 'content-length'], contentDigest: false });
const HMAC = MessageSignature.make({ algorithm: 'hmac-sha256', label: 'app', tag: 'v1', expires: Duration.minutes(2) });
const SHARED_SECRET = { keyid: 'hm-1', key: Redacted.make('rfc9421-shared-secret') };

const REQUEST_SIGNATURES = [
    {
        source: 'RFC 9421 B.2.1',
        scheme: MessageSignature.make({ algorithm: 'rsa-pss-sha512', label: 'sig-b21', components: [], contentDigest: false }),
        key: RSA_PSS_PUBLIC_KEY,
        headers: {
            'signature-input': 'sig-b21=();created=1618884473;keyid="test-key-rsa-pss";nonce="b3k2pp5k7z-50gnwp.yemd"',
            signature:
                'sig-b21=:d2pmTvmbncD3xQm8E9ZV2828BjQWGgiwAaw5bAkgibUopemLJcWDy/lkbbHAve4cRAtx31Iq786U7it++wgGxbtRxf8Udx7zFZsckzXaJMkA7ChG52eSkFxykJeNqsrWH5S+oxNFlD4dzVuwe8DhTSja8xxbR/Z2cOGdCbzR72rgFWhzx2VjBqJzsPLMIQKhO4DGezXehhWwE56YCE+O6c0mKZsfxVrogUvA4HELjVKWmAvtl6UnCh8jYzuVG5WSb/QEVPnP5TmcAnLH1g+s++v6d4s8m0gCw1fV5/SITLq9mhho8K3+7EPYTU8IU1bLhdxO5Nyt8C8ssinQ98Xw9Q==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-key-rsa-pss', nonce: 'b3k2pp5k7z-50gnwp.yemd' },
    },
    {
        source: 'RFC 9421 B.2.2',
        scheme: MessageSignature.make({ algorithm: 'rsa-pss-sha512', label: 'sig-b22', components: ['@authority', 'content-digest', { name: '@query-param', parameters: { name: 'Pet' } }], contentDigest: 'sha-512', tag: 'header-example' }),
        key: RSA_PSS_PUBLIC_KEY,
        headers: {
            'signature-input': 'sig-b22=("@authority" "content-digest" "@query-param";name="Pet");created=1618884473;keyid="test-key-rsa-pss";tag="header-example"',
            signature:
                'sig-b22=:LjbtqUbfmvjj5C5kr1Ugj4PmLYvx9wVjZvD9GsTT4F7GrcQEdJzgI9qHxICagShLRiLMlAJjtq6N4CDfKtjvuJyE5qH7KT8UCMkSowOB4+ECxCmT8rtAmj/0PIXxi0A0nxKyB09RNrCQibbUjsLS/2YyFYXEu4TRJQzRw1rLEuEfY17SARYhpTlaqwZVtR8NV7+4UKkjqpcAoFqWFQh62s7Cl+H2fjBSpqfZUJcsIk4N6wiKYd4je2U/lankenQ99PZfB4jY3I5rSV2DSBVkSFsURIjYErOs0tFTQosMTAoxk//0RoKUqiYY8Bh0aaUEb0rQl3/XaVe4bXTugEjHSw==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-key-rsa-pss', tag: 'header-example' },
    },
    {
        source: 'RFC 9421 B.2.3',
        scheme: MessageSignature.make({ algorithm: 'rsa-pss-sha512', label: 'sig-b23', components: ['date', '@method', '@path', '@query', '@authority', 'content-type', 'content-digest', 'content-length'], contentDigest: 'sha-512' }),
        key: RSA_PSS_PUBLIC_KEY,
        headers: {
            'signature-input': 'sig-b23=("date" "@method" "@path" "@query" "@authority" "content-type" "content-digest" "content-length");created=1618884473;keyid="test-key-rsa-pss"',
            signature:
                'sig-b23=:bbN8oArOxYoyylQQUU6QYwrTuaxLwjAC9fbY2F6SVWvh0yBiMIRGOnMYwZ/5MR6fb0Kh1rIRASVxFkeGt683+qRpRRU5p2voTp768ZrCUb38K0fUxN0O0iC59DzYx8DFll5GmydPxSmme9v6ULbMFkl+V5B1TP/yPViV7KsLNmvKiLJH1pFkh/aYA2HXXZzNBXmIkoQoLd7YfW91kE9o/CCoC1xMy7JA1ipwvKvfrs65ldmlu9bpG6A9BmzhuzF8Eim5f8ui9eH8LZH896+QIF61ka39VBrohr9iyMUJpvRX2Zbhl5ZJzSRxpJyoEZAFL2FUo5fTIztsDZKEgM4cUA==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'test-key-rsa-pss' },
    },
    {
        source: 'RFC 9421 B.2.5',
        scheme: MessageSignature.make({ algorithm: 'hmac-sha256', label: 'sig-b25', components: ['date', '@authority', 'content-type'], contentDigest: false }),
        key: { keyid: 'test-shared-secret', key: { kty: 'oct', k: 'uzvJfB4u3N0Jy4T7NZ75MDVcr8zSTInedJtkgcu46YW4XByzNJjxBdtjUkdJPBtbmHhIDi6pcl8jsasjlTMtDQ' } },
        headers: { 'signature-input': 'sig-b25=("date" "@authority" "content-type");created=1618884473;keyid="test-shared-secret"', signature: 'sig-b25=:pxcQw6G3AjtMBQjwo8XzkZf/bws5LelbaMk5rGIGtE8=:' },
        parameters: { created: RFC_CREATED, keyid: 'test-shared-secret' },
    },
    {
        source: 'RFC 9421 B.2.6',
        scheme: ED25519,
        key: { keyid: 'test-key-ed25519', key: ED25519_PUBLIC_PEM },
        headers: { 'signature-input': 'sig-b26=("date" "@method" "@path" "@authority" "content-type" "content-length");created=1618884473;keyid="test-key-ed25519"', signature: 'sig-b26=:wqcAqbmYJ2ji2glfAMaRy4gruYYnx2nEFN2HN6jrnDnQCK1u02Gb04v9EDgwUPiu4A0w6vuQv5lIp5WPpBKRCw==:' },
        parameters: { created: RFC_CREATED, keyid: 'test-key-ed25519' },
    },
    {
        source: 'OpenSSL ECDSA P-384',
        scheme: MessageSignature.make({ algorithm: 'ecdsa-p384-sha384', components: ED25519.components, contentDigest: false }),
        key: { keyid: 'p384', key: Redacted.make('-----BEGIN PUBLIC KEY-----\nMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAENum6aVhCypYCIWsFkyLJIiz1jKAbu7Lj9X8IPip+T0F7nD6ld9vO+CSZiCVpMuGQIU4jwKGvikkKx7ErTAEwAnI+b/aw9Zck/4blZebptY+Qwpr0YNjFm9eRpzXvJ1hh\n-----END PUBLIC KEY-----') },
        headers: { 'signature-input': 'sig1=("date" "@method" "@path" "@authority" "content-type" "content-length");created=1618884473;keyid="p384"', signature: 'sig1=:TijI+00771ujrJJtd+YEC7d9kMIzzjlSkwo/ihsvgkfEuyv2yt1Gf1cbLnIETwGdLdX/B4RIkwoBvoUS5MaZ0cwAYS85Xn5q8m5W/4AKxamZTlDUhMrCnWfyHESreiJD:' },
        parameters: { created: RFC_CREATED, keyid: 'p384' },
    },
    {
        source: 'OpenSSL RSA PKCS #1 v1.5',
        scheme: MessageSignature.make({ algorithm: 'rsa-v1_5-sha256', components: ED25519.components, contentDigest: false }),
        key: {
            keyid: 'rsa',
            key: Redacted.make(
                '-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAo0aOp2tSde05mENrusu8maXqHx2qR0rnx8At4heRgYGcO7j3IyBFmZKS/s3LoXmLofiz9ZSROiSa+kaq/5B9frUuJfUdxL6jWc3qS/LcAGlO/MMg31UaQeuVW8/DPcKt0lsSqdxVmiwjBFkfNIyHDx2z+KU0zhNJC3ydQLzf5cF1w0gi1zN8taF/nJ6ut9vU2kpg01H2O3s+uXRrOuE7CAEzVEjuOXUzgPUaEfezWy4EVNUcDMyvHXETyxHlNiOfHozYnuRIUJmbcfHeS/zQWMW8khYcNfrF8IOi7Vq/0jhhpwf8XsXvz/dNsVZ1EGB7SVprt2Xr/0M7wLDLfkrmIQIDAQAB\n-----END PUBLIC KEY-----',
            ),
        },
        headers: {
            'signature-input': 'sig1=("date" "@method" "@path" "@authority" "content-type" "content-length");created=1618884473;keyid="rsa"',
            signature:
                'sig1=:HEcXD68/0B5j3H6HeY4mHTKZAfiW4fsXvgOuXyTmqNXCbxRkD7ZpjmTH8OFv0SsgCbTty+34SrwAI0p/f+Sh3KEWoaeN9wxf+dd9p9LxadokL+6eccB7WQQbI2M8gYPG4+Ha4dTUVFqbEbo0Pfdes+iT4xCGSEOgjGlqaFg5RoBQKP4pexzHbev53RVoJJwMFaFAY1NPObn0udA1luIviHY/pbeZQk/MMSytMvPYml6xCIxqq2pGqPQFY724vxu4oona8yrC68uSsGOZ5i3+91KM/APTsYXy0YtEAdpBWiN34RQpFFtZ0PNbdlxS1os7x2L2wf73MxORfFBhMfjG7Q==:',
        },
        parameters: { created: RFC_CREATED, keyid: 'rsa' },
    },
] as const;

const isHttpError = Schema.is(HttpError);
const refusal = <A, E, R>(verified: Effect.Effect<A, E | HttpError, R>) => Effect.flip(verified).pipe(Effect.map((error) => (isHttpError(error) ? error.reason : error)));

// --- [TESTS] ---------------------------------------------------------------------------

const signatureCases = (crypto: Layer.Layer<Mac.Mac | Signature.Signature | Digest.Digest>) => {
    layer(crypto, { buildPerTest: true })((it) => {
        it.effect.each(REQUEST_SIGNATURES)(
            'verifies the $source request signature',
            Effect.fnUntraced(function* ({ scheme, key, headers, parameters }) {
                yield* TestClock.setTime(RFC_CREATED * 1000);
                const { verify } = yield* scheme.loadVerifier([key]);
                const verified = yield* RFC_REQUEST.pipe(HttpClientRequest.setHeaders(headers), HttpServerRequest.fromClientRequest, verify);
                assert.deepStrictEqual(verified.parameters, parameters);
            }),
        );

        it.effect(
            'verifies the RFC 9421 B.2.4 response signature',
            Effect.fnUntraced(function* () {
                yield* TestClock.setTime(RFC_CREATED * 1000);
                const scheme = MessageSignature.make({ algorithm: 'ecdsa-p256-sha256', label: 'sig-b24', components: ['@status', 'content-type', 'content-digest', 'content-length'], contentDigest: 'sha-512' });
                const response = HttpClientResponse.fromWeb(
                    RFC_REQUEST,
                    new Response('{"message": "good dog"}', {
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
                const { verifyResponse } = yield* scheme.loadVerifier([{ keyid: 'test-key-ecc-p256', key: ECC_P256_PUBLIC_PEM }]);
                const verified = yield* verifyResponse(response);
                assert.deepStrictEqual(verified.parameters, { created: RFC_CREATED, keyid: 'test-key-ecc-p256' });
            }),
        );

        it.effect.each([
            { format: 'PEM', key: ED25519_PRIVATE_PEM },
            { format: 'JWK', key: ED25519_PRIVATE_JWK },
        ])(
            'signs with the RFC 9421 Ed25519 private key in $format form as OpenSSL signs the same signature base',
            Effect.fnUntraced(function* ({ key }) {
                yield* TestClock.setTime(RFC_CREATED * 1000);
                const { sign } = yield* ED25519.loadSigner([{ keyid: 'test-key-ed25519', key }]);
                const { headers } = yield* sign(RFC_REQUEST);
                assert.strictEqual(headers['signature-input'], 'sig-b26=("date" "@method" "@path" "@authority" "content-type" "content-length");created=1618884473;alg="ed25519";keyid="test-key-ed25519"');
                assert.strictEqual(headers['signature'], 'sig-b26=:JHzKkAhEs9WMh8uKzKV8iLyuQDKUQw8lMPFiBS2TBuKQlx6Mi35F+sW10YKsRbxNH+iz6avUM8k6ztMb0hMGBQ==:');
            }),
        );

        it.effect.each([
            { body: 'a JSON body', algorithm: 'sha-256', request: HttpClientRequest.removeHeader(RFC_REQUEST, 'content-digest'), digest: 'sha-256=:X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE=:' },
            { body: 'a JSON body', algorithm: 'sha-512', request: RFC_REQUEST, digest: RFC_REQUEST.headers['content-digest'] },
            { body: 'no body', algorithm: 'sha-256', request: HttpClientRequest.get('https://example.com/foo'), digest: 'sha-256=:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=:' },
        ] as const)(
            'signs a request with $body under its RFC 9530 $algorithm content digest',
            Effect.fnUntraced(function* ({ algorithm, request, digest }) {
                const { sign } = yield* MessageSignature.make({ algorithm: 'hmac-sha256', contentDigest: algorithm }).loadSigner([SHARED_SECRET]);
                assert.strictEqual((yield* sign(request)).headers['content-digest'], digest);
            }),
        );

        it.effect(
            'verifies the label, tag, nonce, and expiration a request was signed with',
            Effect.fnUntraced(function* () {
                const [{ sign }, { verify }] = yield* Effect.all([HMAC.loadSigner([SHARED_SECRET]), HMAC.loadVerifier([SHARED_SECRET])]);
                const { label, parameters } = yield* sign(RFC_REQUEST, { nonce: 'n-1' }).pipe(Effect.map(HttpServerRequest.fromClientRequest), Effect.flatMap(verify));
                assert.deepStrictEqual({ label, parameters }, { label: 'app', parameters: { created: 0, expires: 120, alg: 'hmac-sha256', keyid: 'hm-1', tag: 'v1', nonce: 'n-1' } });
            }),
        );

        it.effect.each([
            { change: 'another body', modify: HttpClientRequest.bodyUint8Array(BODY.toReversed(), 'application/json'), reason: { _tag: 'Mismatch' } },
            { change: 'another host', modify: HttpClientRequest.setUrl('https://other.example/foo?param=Value&Pet=dog'), reason: { _tag: 'Mismatch' } },
            { change: 'another method', modify: HttpClientRequest.setMethod('PUT'), reason: { _tag: 'Mismatch' } },
            { change: 'another expiration', modify: HttpClientRequest.setHeader('signature-input', 'app=("@method" "@target-uri" "content-digest");created=0;expires=9120;alg="hmac-sha256";keyid="hm-1";tag="v1"'), reason: { _tag: 'Mismatch' } },
            { change: 'a covered field missing under another algorithm', modify: flow(HttpClientRequest.setHeader('signature-input', 'app=("date" "@method" "@target-uri" "content-digest");created=0;alg="ed25519";keyid="hm-1";tag="v1"'), HttpClientRequest.removeHeader('date')), reason: { _tag: 'Unsigned' } },
            { change: 'no signature', modify: HttpClientRequest.removeHeader('signature'), reason: { _tag: 'Unsigned' } },
            { change: 'no signature input', modify: HttpClientRequest.removeHeader('signature-input'), reason: { _tag: 'Unsigned' } },
            { change: 'malformed signature input', modify: HttpClientRequest.setHeader('signature-input', 'app=(("'), reason: { _tag: 'Unsigned' } },
            { change: 'no content digest', modify: HttpClientRequest.removeHeader('content-digest'), reason: { _tag: 'Unsigned' } },
        ] as const)(
            'refuses a signed request with $change as $reason._tag',
            Effect.fnUntraced(function* ({ modify, reason }) {
                const [{ sign }, { verify }] = yield* Effect.all([HMAC.loadSigner([SHARED_SECRET]), HMAC.loadVerifier([SHARED_SECRET])]);
                assert.deepStrictEqual(yield* sign(RFC_REQUEST).pipe(Effect.map(flow(modify, HttpServerRequest.fromClientRequest)), Effect.flatMap(verify), refusal), reason);
            }),
        );

        it.effect.each([
            { condition: 'another tag', policy: { label: 'app', tag: 'v2' }, reason: { _tag: 'Mismatch' } },
            { condition: 'another label', policy: { label: 'proxy', tag: 'v1' }, reason: { _tag: 'Unsigned' } },
            { condition: 'fewer covered components', policy: { label: 'app', tag: 'v1', components: ['@method'] }, reason: { _tag: 'Unsigned' } },
        ] as const)(
            'refuses a valid signature made with $condition than the verifier requires as $reason._tag',
            Effect.fnUntraced(function* ({ policy, reason }) {
                const [{ sign }, { verify }] = yield* Effect.all([MessageSignature.make({ algorithm: 'hmac-sha256', ...policy }).loadSigner([SHARED_SECRET]), HMAC.loadVerifier([SHARED_SECRET])]);
                assert.deepStrictEqual(yield* sign(RFC_REQUEST).pipe(Effect.map(HttpServerRequest.fromClientRequest), Effect.flatMap(verify), refusal), reason);
            }),
        );

        it.effect(
            'refuses an HMAC signature keyed with the public key an Ed25519 verifier holds',
            Effect.fnUntraced(function* () {
                const [{ sign }, { verify }] = yield* Effect.all([MessageSignature.make({ algorithm: 'hmac-sha256' }).loadSigner([ED25519_PUBLIC_PEM]), MessageSignature.make({ algorithm: 'ed25519' }).loadVerifier([ED25519_PUBLIC_PEM])]);
                assert.deepStrictEqual(yield* sign(RFC_REQUEST).pipe(Effect.map(HttpServerRequest.fromClientRequest), Effect.flatMap(verify), refusal), { _tag: 'Mismatch' });
            }),
        );

        it.effect(
            'verifies a request signed with two keys under either one',
            Effect.fnUntraced(function* () {
                const scheme = MessageSignature.make({ algorithm: 'hmac-sha256', label: 'rot' });
                const keys = [
                    { keyid: 'k1', key: Redacted.make('old secret') },
                    { keyid: 'k2', key: Redacted.make('new secret') },
                ] as const;
                const { sign } = yield* scheme.loadSigner(keys);
                const verifiers = yield* Effect.forEach(keys, (key) => scheme.loadVerifier([key]));
                const signed = HttpServerRequest.fromClientRequest(yield* sign(RFC_REQUEST));
                const verified = yield* Effect.forEach(verifiers, ({ verify }) => verify(signed));
                assert.deepStrictEqual(
                    verified.map(({ label, parameters: { keyid } }) => [label, keyid]),
                    [
                        ['rot_1', 'k1'],
                        ['rot_2', 'k2'],
                    ],
                );
                yield* TestClock.adjust('301 seconds');
                assert.deepStrictEqual(yield* Effect.forEach(verifiers, ({ verify }) => refusal(verify(signed))), [
                    { _tag: 'Stale', skew: Duration.seconds(301) },
                    { _tag: 'Stale', skew: Duration.seconds(301) },
                ]);
            }),
        );

        it.effect(
            'hashes a body once and checks one signature on each side, whatever the message holds beside it',
            Effect.fnUntraced(function* () {
                const scheme = MessageSignature.make({ algorithm: 'hmac-sha256', components: ['@method', 'date', 'host', 'content-type', 'content-length'] });
                const [checks, digests] = yield* Effect.all([Ref.make(0), Ref.make(0)]);
                const counted = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
                    effect.pipe(
                        Effect.updateService(Mac.Mac, (mac) => ({ ...mac, verify: (key, signature, data) => Effect.andThen(Ref.update(checks, Number.increment), mac.verify(key, signature, data)) })),
                        Effect.updateService(Digest.Digest, ({ digest, digestHex }) => ({ digestHex, digest: (algorithm, data) => Effect.andThen(Ref.update(digests, Number.increment), digest(algorithm, data)) })),
                    );
                const { sign } = yield* counted(scheme.loadSigner([SHARED_SECRET, SHARED_SECRET, SHARED_SECRET]));
                const signed = HttpServerRequest.fromClientRequest(yield* sign(RFC_REQUEST));
                assert.strictEqual(yield* Ref.getAndSet(digests, 0), 1);
                const { verify } = yield* counted(scheme.loadVerifier([SHARED_SECRET]));
                yield* verify(signed);
                assert.deepStrictEqual([yield* Ref.get(checks), yield* Ref.get(digests)], [1, 1]);
            }),
        );

        it.effect(
            'keeps each signature a message already holds, so that parties sign in turn and one replaces its own',
            Effect.fnUntraced(function* () {
                const application = MessageSignature.make({ algorithm: 'ed25519', label: 'app', contentDigest: 'sha-512' });
                const proxy = MessageSignature.make({ algorithm: 'hmac-sha256', label: 'proxy', components: ['@request-target', { name: 'signature', parameters: { key: 'app' } }], contentDigest: 'sha-512' });
                const [first, second] = yield* Effect.all([application.loadSigner([{ keyid: 'app', key: ED25519_PRIVATE_PEM }]), proxy.loadSigner([SHARED_SECRET])]);
                const digests = `sha-256=:X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE=:,${RFC_REQUEST.headers['content-digest']}`;
                const signed = yield* RFC_REQUEST.pipe(HttpClientRequest.setHeader('content-digest', digests), first.sign, Effect.flatMap(second.sign));
                yield* TestClock.adjust('10 seconds');
                const received = HttpServerRequest.fromClientRequest(yield* second.sign(signed));
                const verified = yield* Effect.all([Effect.flatMap(application.loadVerifier([{ keyid: 'app', key: ED25519_PUBLIC_PEM }]), ({ verify }) => verify(received)), Effect.flatMap(proxy.loadVerifier([SHARED_SECRET]), ({ verify }) => verify(received))]);
                assert.deepStrictEqual(
                    verified.map(({ label, parameters: { created } }) => [label, created]),
                    [
                        ['app', 0],
                        ['proxy', 10],
                    ],
                );
            }),
        );

        it.effect(
            'signs the address of a request without the fragment and credentials no server receives',
            Effect.fnUntraced(function* () {
                const [{ sign }, { verify }] = yield* Effect.all([HMAC.loadSigner([SHARED_SECRET]), HMAC.loadVerifier([SHARED_SECRET])]);
                const signed = yield* sign(HttpClientRequest.setUrl(RFC_REQUEST, 'https://user:pass@example.com/foo?param=Value&Pet=dog#part'));
                yield* verify(HttpServerRequest.fromWeb(new Request('https://example.com/foo?param=Value&Pet=dog', { method: 'POST', headers: { ...signed.headers }, body: BODY })));
            }),
        );

        it.effect(
            'layerMiddleware tells a handler who signed, answers a request sent again with 401 before its body is read, and tells an unsigned one what to sign',
            Effect.fnUntraced(function* () {
                const policy = MessageSignature.make({ algorithm: 'hmac-sha256', label: 'app', tag: 'v1' });
                const accepted = yield* Ref.make<ReadonlySet<string>>(new Set());
                const accept = ({ parameters: { nonce = '' } }: { readonly parameters: { readonly nonce?: string } }) =>
                    Effect.filterOrFail(
                        Ref.modify(accepted, (nonces) => [!nonces.has(nonce), new Set([...nonces, nonce])]),
                        (isFresh) => isFresh,
                        () => HttpError.of({ _tag: 'Mismatch' }, 'nonce'),
                    );
                const routes = HttpRouter.add(
                    'POST',
                    '/foo',
                    Effect.map(MessageSignature.verified, ({ parameters: { keyid = '' } }) => HttpServerResponse.text(keyid)),
                ).pipe(Layer.provide(MessageSignature.layerMiddleware({ ...policy, keys: [SHARED_SECRET], accept })));
                const { handler, dispose } = HttpRouter.toWebHandler(Layer.provide(routes, crypto), { disableLogger: true });
                yield* Effect.addFinalizer(() => Effect.promise(dispose));
                const { sign } = yield* policy.loadSigner([SHARED_SECRET]);
                const send = Effect.fnUntraced(function* (headers: Record.ReadonlyRecord<string, string>) {
                    const request = new Request('https://example.com/foo', { method: 'POST', headers, body: BODY });
                    const response = yield* Effect.promise(() => handler(request));
                    return { status: response.status, wanted: response.headers.get('accept-signature'), text: yield* Effect.promise(() => response.text()), bodyRead: request.bodyUsed };
                });
                const { headers } = yield* TestClock.withLive(sign(HttpClientRequest.setUrl(RFC_REQUEST, 'https://example.com/foo'), { nonce: 'n-1' }));
                const [first, again, unsigned] = yield* Effect.forEach([headers, headers, {}], send);
                assert.deepStrictEqual([first?.status, first?.text, first?.bodyRead, first?.wanted], [200, 'hm-1', true, null]);
                assert.deepStrictEqual([again?.status, again?.bodyRead], [401, false]);
                assert.deepStrictEqual([unsigned?.status, unsigned?.wanted], [401, 'app=("@method" "@target-uri" "content-digest");created;alg="hmac-sha256";tag="v1"']);
            }),
        );

        it.effect(
            'lets a request through layerMiddleware that layerClient signed',
            Effect.fnUntraced(function* () {
                const policy = { algorithm: 'hmac-sha256', keys: [SHARED_SECRET] } as const;
                const routes = Layer.provideMerge(HttpRouter.add('POST', '/foo', HttpServerResponse.empty()), MessageSignature.layerMiddleware(policy));
                const { handler, dispose } = HttpRouter.toWebHandler(Layer.provide(routes, crypto), { disableLogger: true });
                yield* Effect.addFinalizer(() => Effect.promise(dispose));
                const client = MessageSignature.layerClient(policy).pipe(Layer.provide(FetchHttpClient.layer), Layer.provide(Layer.succeed(FetchHttpClient.Fetch, (input, init) => handler(new Request(input, init)))));
                const { status } = yield* HttpClient.execute(RFC_REQUEST).pipe(Effect.provide(client), TestClock.withLive);
                assert.strictEqual(status, 204);
            }),
        );

        it.effect(
            'binds a response signature to the authority of the request it answers',
            Effect.fnUntraced(function* () {
                const scheme = MessageSignature.make({ algorithm: 'hmac-sha256', components: ['@status', { name: '@authority', parameters: { req: true } }] });
                const [{ signResponse }, { verifyResponse }] = yield* Effect.all([scheme.loadSigner([SHARED_SECRET]), scheme.loadVerifier([SHARED_SECRET])]);
                const signed = yield* signResponse(HttpServerResponse.text('accepted', { status: 202 }), { request: HttpServerRequest.fromClientRequest(RFC_REQUEST) });
                yield* verifyResponse(HttpClientResponse.fromWeb(RFC_REQUEST, HttpServerResponse.toWeb(signed)));
                assert.deepStrictEqual(yield* HttpClientResponse.fromWeb(HttpClientRequest.setUrl(RFC_REQUEST, 'https://other.example/foo'), HttpServerResponse.toWeb(signed)).pipe(verifyResponse, refusal), { _tag: 'Mismatch' });
            }),
        );

        it.effect.each([
            { condition: 'a signer with its own public key', loading: Effect.asVoid(ED25519.loadSigner([ED25519_PUBLIC_PEM])) },
            { condition: 'an ed25519 verifier with a P-256 public key', loading: Effect.asVoid(ED25519.loadVerifier([ECC_P256_PUBLIC_PEM])) },
            { condition: 'an ed25519 verifier with text without a PEM block', loading: Effect.asVoid(ED25519.loadVerifier([Redacted.make('JrQLj5P/89iXES9+vFgrIy29clF9CC/oPPsw3c5D0bs=')])) },
            { condition: 'an hmac-sha256 verifier with an Ed25519 private key', loading: Effect.asVoid(HMAC.loadVerifier([ED25519_PRIVATE_JWK])) },
        ])(
            'refuses to load $condition',
            Effect.fnUntraced(function* ({ loading }) {
                const refused = yield* Effect.flip(loading);
                assert.strictEqual(refused.reason._tag, 'InvalidKey');
            }),
        );
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { signatureCases };
