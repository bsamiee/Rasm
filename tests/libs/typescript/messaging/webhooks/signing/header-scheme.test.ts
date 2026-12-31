import { Buffer } from 'node:buffer';
import { createHmac } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpError } from '@rasm/http/errors';
import { Discord } from '@rasm/webhooks/providers/discord';
import { GitHub } from '@rasm/webhooks/providers/github';
import { Paddle } from '@rasm/webhooks/providers/paddle';
import { Slack } from '@rasm/webhooks/providers/slack';
import { Stripe } from '@rasm/webhooks/providers/stripe';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { HeaderScheme } from '@rasm/webhooks/signing/header-scheme';
import { SigningKey } from '@rasm/webhooks/signing/key';
import { Array, Bytes, Cause, DateTime, Duration, Effect, Layer, Number, Option, Redacted, Ref } from 'effect';
import { Mac, Signature } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';
import { Webhook, WebhookAsymmetric, WebhookAsymmetricSigner } from 'standardwebhooks';
import { outcome } from '#/outcome';

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const endpointId = 'ep_interoperability_1';
const url = 'https://hooks.example.com/in';

const label = /sha256|\bv1a?\b/v;
const tail = /.{4}$/v;

const ed25519Foreign = 'whsk_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const ed25519Private = 'whsk_nWGxne/9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A=';
const ed25519Public = 'whpk_11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=';

const providerAt = 1_731_705_121;
const providerBody = encoder.encode('{"fixture": "café", "count": 17}\n');
const providerId = 'fixture-message-17';

const standardAt = 1_614_265_330;
const standardBody = '{"test": 2432232314}';
const standardId = 'msg_p5jXN8AQM9LWM0D4loKWxJek';
const standardSecret = 'whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw';
const standardSigned = 'v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=';

const addForeignEntries = (signatureText: string) => `${signatureText.replace(',', ',v1=00ff,v0=abcd,')},v1=abcd`;
const postBytes = (bytes: Uint8Array) => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(bytes, 'application/json'));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [VECTORS]

it.effect.each([
    { name: 'Standard Webhooks HMAC-SHA256', source: 'https://github.com/standard-webhooks/standard-webhooks/blob/main/libraries/javascript/src/webhook.test.ts', scheme: HeaderScheme.standard, header: 'webhook-signature', secret: standardSecret, signatureText: standardSigned },
    {
        name: 'Standard Webhooks raw 256-byte binary payload',
        source: 'Standard Webhooks v1 HMAC-SHA256 over bytes 0x00..0xff',
        scheme: HeaderScheme.standard,
        header: 'webhook-signature',
        secret: standardSecret,
        bytes: Uint8Array.from({ length: 256 }, (_, index) => index),
        signatureText: 'v1,sEcZ042G8Crqgxbybb3y0eDxQR3TcfYsk11I1XULhSI=',
    },
    {
        name: 'Standard Webhooks Ed25519 v1a (RFC 8032 §7.1 test key)',
        source: 'RFC 8032 §7.1 / Standard Webhooks v1a',
        scheme: HeaderScheme.standard,
        header: 'webhook-signature',
        secret: ed25519Private,
        verifyKey: ed25519Public,
        foreign: ed25519Foreign,
        signatureText: 'v1a,fldxM4gAKugP6nnt1hdz3sgGfZ6d99nzrMFnZOELIxbzEHoVmAb2ADpkJK7zgPePmPsle0zV9jSeGlHFG2NVAw==',
    },
    {
        name: 'Svix',
        source: 'https://docs.svix.com/receiving/verifying-payloads/how-manual',
        scheme: HeaderScheme.standardWithPrefix('svix'),
        header: 'svix-signature',
        secret: 'whsec_plJ3nmyCDGBKInavdOK15jsl',
        id: 'msg_loFOjxBNrRLzqYUf',
        signedAt: 1_731_705_121,
        bytes: encoder.encode('{"event_type":"ping","data":{"success":true}}'),
        signatureText: 'v1,rAvfW3dJ/X/qxhsaXPOyyCGmRKsaKWcsNccKXlIktD0=',
    },
    {
        name: 'GitHub',
        source: 'https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries',
        scheme: GitHub.scheme,
        header: 'x-hub-signature-256',
        secret: "It's a Secret to Everybody",
        bytes: encoder.encode('Hello, World!'),
        signatureText: 'sha256=757107ea0eb2509fc211221cce984b8a37570b6d7586c22c46f4379c8b043e17',
        crowd: (signatureText: string) => `sha256=00ff,${signatureText},sha256=abcd`,
    },
    {
        name: 'Tailscale',
        source: 'https://tailscale.com/kb/1213/webhooks',
        scheme: Tailscale.scheme,
        header: 'tailscale-webhook-signature',
        secret: 'tskey-webhook-kExample1CNTRL-0123456789abcdef',
        signedAt: 1_663_781_880,
        bytes: encoder.encode('[{"timestamp":"2022-09-21T13:37:51.658918-04:00","version":1,"type":"test","tailnet":"example.com","message":"This is a test event","data":null}]'),
        signatureText: 't=1663781880,v1=1d3b2cdcad5c8c64af84284e332b174a087ebf35d68a417c46371ec97574d3f5',
        crowd: addForeignEntries,
    },
    {
        name: 'Stripe',
        source: 'https://docs.stripe.com/webhooks/signature',
        scheme: Stripe.scheme,
        header: 'stripe-signature',
        secret: 'whsec_stripeexamplesecret',
        signedAt: 1_492_774_577,
        bytes: encoder.encode('{"id":"evt_1","object":"event"}'),
        signatureText: 't=1492774577,v1=3c9d0dd9cf25b86ddd4ce4a4d6adbf58ea11e924b829fd7d28481310f7411b9e',
        crowd: addForeignEntries,
    },
])(
    'signs and verifies $name ($source) and refuses tampered, forged, or unsigned requests',
    Effect.fnUntraced(function* ({ scheme, header, secret, verifyKey = secret, foreign = 'whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD', id = standardId, signedAt = standardAt, bytes = encoder.encode(standardBody), signatureText, crowd = (value: string) => `v1,AAAA v9,BBBB ${value} v1,CCCC` }) {
        const [signer, verifier, forger] = yield* Effect.all([scheme.loadSigner([Redacted.make(secret)]), scheme.loadVerifier([Redacted.make(verifyKey)]), scheme.loadSigner([Redacted.make(foreign)])]);
        yield* Duration.seconds(signedAt).pipe(Duration.toMillis, TestClock.setTime);
        const [signedRequest, forgedRequest] = yield* Effect.all([signer.sign(postBytes(bytes), { nonce: id }), forger.sign(postBytes(bytes), { nonce: id })]);
        assertSome(Headers.get(signedRequest.headers, header), signatureText);
        const verify = (request: HttpClientRequest.HttpClientRequest) => verifier.verify(HttpServerRequest.fromClientRequest(request));
        yield* verify(signedRequest);
        yield* signedRequest.pipe(HttpClientRequest.setHeader(header, crowd(signatureText)), verify);
        const failures = yield* Effect.forEach(
            [
                HttpClientRequest.bodyUint8Array(signedRequest, bytes.subarray(1), 'application/json'),
                HttpClientRequest.setHeader(signedRequest, header, crowd(signatureText.replace(tail, ''))),
                HttpClientRequest.setHeader(signedRequest, header, signatureText.replace(label, 'v9')),
                forgedRequest,
                HttpClientRequest.removeHeader(signedRequest, header),
            ],
            (bad) =>
                bad.pipe(
                    verify,
                    Effect.flip,
                    Effect.map((error) => (error._tag === 'HttpError' ? error.reason._tag : error._tag)),
                ),
        );
        assert.deepStrictEqual(failures, ['Mismatch', 'Mismatch', 'Mismatch', 'Mismatch', 'Unsigned']);
    }, Effect.provide(layer)),
);

it.effect(
    'Slack matches its published form signature (https://docs.slack.dev/authentication/verifying-requests-from-slack/)',
    Effect.fnUntraced(function* () {
        const body =
            'token=xyzz0WbapA4vBCDEFasx0q6G&team_id=T1DC2JH3J&team_domain=testteamnow&channel_id=G8PSS9T3V&channel_name=foobar&user_id=U2CERLKJA&user_name=roadrunner&command=%2Fwebhook-collect&text=&response_url=https%3A%2F%2Fhooks.slack.com%2Fcommands%2FT1DC2JH3J%2F397700885554%2F96rGlfmibIGlgcZRskXaIFfN&trigger_id=398738663015.47445629121.803a0bc887a14d10d2c447fce8b6703c';
        const headers = { 'x-slack-request-timestamp': '1531420618', 'x-slack-signature': 'v0=a2114d57b48eac39b9ad189dd8316235a7b4a8d21a10bd27519666489c69b503' };
        yield* TestClock.setTime(1_531_420_618_000);
        const key = Redacted.make('8f742231b10e8888abcd99yyyzzz85a5');
        const [{ sign }, { verify }] = yield* Effect.all([Slack.scheme.loadSigner([key]), Slack.scheme.loadVerifier([key])]);
        const request = HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(encoder.encode(body), 'application/x-www-form-urlencoded'));
        const signedRequest = yield* sign(request, { nonce: providerId });
        assert.include(signedRequest.headers, headers);
        yield* verify(request.pipe(HttpClientRequest.setHeaders(headers), HttpServerRequest.fromClientRequest));
    }, Effect.provide(layer)),
);

it.effect(
    'Paddle verifies horizontal whitespace between signature entries',
    Effect.fnUntraced(function* () {
        yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
        const { verify } = yield* Paddle.scheme.loadVerifier([Redacted.make('paddle-fixture-secret')]);
        const request = HttpClientRequest.setHeader(postBytes(providerBody), 'paddle-signature', 'ts=1731705121; h1=cc331b159f8aff5d45336ba410d251837eb9f306dcc21e4fac21f436380cc5f0');
        yield* verify(HttpServerRequest.fromClientRequest(request));
    }, Effect.provide(layer)),
);

it.effect(
    'Discord matches independent OpenSSL Ed25519 signature using the RFC 8032 section 7.1 test key (https://discord.com/developers/docs/interactions/overview)',
    Effect.fnUntraced(function* () {
        yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
        const privateKey = yield* Signature.privateKey(Signature.ed25519, yield* Effect.fromResult(Hex.decode('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60')));
        const [{ sign }, { verify }] = yield* Effect.all([Discord.scheme.loadSigner([privateKey]), Discord.scheme.loadVerifier([Redacted.make('d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a')])]);
        const body = postBytes(providerBody);
        const headers = { 'x-signature-timestamp': '1731705121', 'x-signature-ed25519': '092b307f9717926a51d2761ac77b9ccca8c1bbf9f8784e1c06b180de3919c19df9447a2cb484452aeb8614dad1b8d2eb716190e94f886cc9f5510c255186b30f' };
        assert.include((yield* sign(body, { nonce: providerId })).headers, headers);
        const reference = HttpClientRequest.setHeaders(body, headers);
        yield* verify(HttpServerRequest.fromClientRequest(reference));
        const changeFailure = yield* reference.pipe(HttpClientRequest.bodyUint8Array(encoder.encode('{"fixture":"changed"}'), 'application/json'), HttpServerRequest.fromClientRequest, verify, Effect.flip);
        assertInstanceOf(changeFailure, HttpError);
        assert.strictEqual(changeFailure.reason._tag, 'Mismatch');
    }, Effect.provide(layer)),
);

// --- [SIGNATURES]

it.effect.each([
    { label: 'no id header', change: HttpClientRequest.removeHeader('webhook-id'), reason: 'Unsigned', subject: 'webhook-id' },
    { label: 'empty id header', change: HttpClientRequest.setHeader('webhook-id', ''), reason: 'Unsigned', subject: 'webhook-id' },
    { label: 'no timestamp header', change: HttpClientRequest.removeHeader('webhook-timestamp'), reason: 'Unsigned', subject: 'webhook-timestamp' },
    { label: 'empty timestamp header', change: HttpClientRequest.setHeader('webhook-timestamp', ''), reason: 'Unsigned', subject: 'webhook-timestamp' },
    { label: 'out-of-range safe integer timestamp', change: HttpClientRequest.setHeader('webhook-timestamp', '9007199254740991'), reason: 'Unsigned', subject: 'webhook-timestamp' },
    { label: 'non-numeric timestamp', change: HttpClientRequest.setHeader('webhook-timestamp', 'hello'), reason: 'Unsigned', subject: 'webhook-timestamp' },
    { label: 'signature entry holding no value', change: HttpClientRequest.setHeader('webhook-signature', 'v1,'), reason: 'Mismatch', subject: 'webhook-signature' },
])(
    'refuses standard request with $label as $reason on $subject',
    Effect.fnUntraced(function* ({ change, reason, subject }) {
        const [{ sign }, { verify }] = yield* Effect.all([HeaderScheme.standard.loadSigner([Redacted.make(standardSecret)]), HeaderScheme.standard.loadVerifier([Redacted.make(standardSecret)])]);
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signedRequest = yield* sign(postBytes(encoder.encode(standardBody)), { nonce: standardId });
        const failure = yield* Effect.flip(verify(HttpServerRequest.fromClientRequest(change(signedRequest))));
        assertInstanceOf(failure, HttpError);
        assert.deepStrictEqual([failure.reason._tag, failure.subject], [reason, subject]);
    }, Effect.provide(layer)),
);

it.effect(
    'ignores malformed signature entries before a valid standard signature',
    Effect.fnUntraced(function* () {
        const [{ sign }, { verify }] = yield* Effect.all([HeaderScheme.standard.loadSigner([Redacted.make(standardSecret)]), HeaderScheme.standard.loadVerifier([Redacted.make(standardSecret)])]);
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signedRequest = yield* sign(postBytes(encoder.encode(standardBody)), { nonce: standardId });
        const mixed = HttpClientRequest.setHeader(signedRequest, 'webhook-signature', `v1 v1,not-base64! ${standardSigned}`);
        assert.deepStrictEqual(yield* verify(HttpServerRequest.fromClientRequest(mixed)), { parameters: { nonce: standardId }, unsignedId: undefined, credentialInUrl: false });
    }, Effect.provide(layer)),
);

it.effect(
    'hashes a body once for each secret it holds, however many signatures a request brings',
    Effect.fnUntraced(function* () {
        const hashed = yield* Ref.make(0);
        const count = <A, E>(run: Effect.Effect<A, E>) => Effect.andThen(Ref.update(hashed, Number.increment), run);
        const counted = Layer.effect(
            Mac.Mac,
            Effect.map(Mac.Mac, (mac) => ({ ...mac, sign: (key: Mac.Key, data: Uint8Array) => count(mac.sign(key, data)), verify: (key: Mac.Key, tag: Uint8Array, data: Uint8Array) => count(mac.verify(key, tag, data)) })),
        ).pipe(Layer.provide(layer));
        const { verify } = yield* HeaderScheme.standard.loadVerifier([Redacted.make(standardSecret), Redacted.make('whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD')]).pipe(Effect.provide(counted));
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signature = Array.makeBy(200, () => standardSigned.replace('g0hM', 'AAAA')).join(' ');
        const forgedRequest = postBytes(encoder.encode(standardBody)).pipe(HttpClientRequest.setHeaders({ 'webhook-id': standardId, 'webhook-timestamp': `${standardAt}`, 'webhook-signature': signature }));
        yield* Ref.set(hashed, 0);
        yield* Effect.flip(verify(HttpServerRequest.fromClientRequest(forgedRequest)));
        assert.strictEqual(yield* Ref.get(hashed), 2);
    }, Effect.provide(layer)),
);

it.effect(
    'signs only the bytes of a view into a larger buffer',
    Effect.fnUntraced(function* () {
        const { sign } = yield* HeaderScheme.standard.loadSigner([Redacted.make(standardSecret)]);
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const view = encoder.encode(`--${standardBody}--`).subarray(2, -2);
        const signedRequest = yield* sign(postBytes(view), { nonce: standardId });
        assertSome(Headers.get(signedRequest.headers, 'webhook-signature'), standardSigned);
    }, Effect.provide(layer)),
);

it.effect(
    'signs a UTF-8 BOM as raw payload bytes so stripping it breaks verification',
    Effect.fnUntraced(function* () {
        const [{ sign }, { verify }] = yield* Effect.all([HeaderScheme.standard.loadSigner([Redacted.make(standardSecret)]), HeaderScheme.standard.loadVerifier([Redacted.make(standardSecret)])]);
        const standardBytes = encoder.encode(standardBody);
        const markedRequest = yield* sign(postBytes(Bytes.concat([encoder.encode('\uFEFF'), standardBytes])), { nonce: standardId });
        yield* verify(HttpServerRequest.fromClientRequest(markedRequest));
        const stripped = yield* markedRequest.pipe(HttpClientRequest.bodyUint8Array(standardBytes, 'application/json'), HttpServerRequest.fromClientRequest, verify, Effect.flip);
        assertInstanceOf(stripped, HttpError);
        assert.strictEqual(stripped.reason._tag, 'Mismatch');
    }, Effect.provide(layer)),
);

it.effect(
    'reads its own entries back, whatever their case and Base64 padding',
    Effect.fnUntraced(function* () {
        const padded = HeaderScheme.hmac('x-signature', { label: 'Sig', timestamp: { entry: 'Time' }, encoding: Base64 });
        const key = Redacted.make('tskey-webhook-kExample1CNTRL-0123456789abcdef');
        const [{ sign }, { verify }] = yield* Effect.all([padded.loadSigner([key]), padded.loadVerifier([key])]);
        const bytes = encoder.encode('[{"type":"test"}]');
        const signedRequest = yield* sign(postBytes(bytes), { nonce: 'msg_1' });
        assert.match(Option.getOrThrow(Headers.get(signedRequest.headers, padded.signatureHeader)), /^Time=0,Sig=[\d+\/A-Za-z]{43}=$/v);
        yield* verify(HttpServerRequest.fromClientRequest(signedRequest));
    }, Effect.provide(layer)),
);

// --- [KEYS]

it.effect.each([
    { label: 'a signing secret of no bytes', refusal: outcome(HeaderScheme.standard.loadVerifier([Redacted.make('whsec_')])) },
    { label: 'an empty token', refusal: outcome(HeaderScheme.bearer.loadVerifier([Redacted.make('')])) },
])(
    'refuses $label',
    Effect.fnUntraced(function* ({ refusal }) {
        assert.strictEqual(yield* refusal, 'InvalidKey');
    }, Effect.provide(layer)),
);

it.effect(
    'verifies with a standard secret given without its prefix',
    Effect.fnUntraced(function* () {
        const { verify } = yield* HeaderScheme.standard.loadVerifier([Redacted.make(standardSecret.slice('whsec_'.length))]);
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signedRequest = postBytes(encoder.encode(standardBody)).pipe(HttpClientRequest.setHeaders({ 'webhook-id': standardId, 'webhook-timestamp': `${standardAt}`, 'webhook-signature': standardSigned }));
        assert.deepStrictEqual(yield* verify(HttpServerRequest.fromClientRequest(signedRequest)), { parameters: { nonce: standardId }, unsignedId: undefined, credentialInUrl: false });
    }, Effect.provide(layer)),
);

it.effect(
    'signs and verifies by a key that stays outside the process, as the published vector does',
    Effect.fnUntraced(function* () {
        const externalKey = SigningKey.symmetric('v1', (content) =>
            Effect.sync(() =>
                createHmac('sha256', Buffer.from(standardSecret.slice('whsec_'.length), 'base64'))
                    .update(content)
                    .digest(),
            ),
        );
        const [{ sign }, { verify }] = yield* Effect.all([HeaderScheme.standard.loadSigner([externalKey]), HeaderScheme.standard.loadVerifier([externalKey])]);
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signedRequest = yield* sign(postBytes(encoder.encode(standardBody)), { nonce: standardId });
        assertSome(Headers.get(signedRequest.headers, 'webhook-signature'), standardSigned);
        const forgedRequest = HttpClientRequest.bodyUint8Array(signedRequest, encoder.encode('{}'), 'application/json');
        assert.deepStrictEqual(yield* Effect.forEach([signedRequest, forgedRequest], (request) => outcome(verify(HttpServerRequest.fromClientRequest(request)))), ['accepted', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'standard', refuse: (key: Mac.Key) => Effect.flip(HeaderScheme.standard.loadVerifier([key])) },
    { label: 'Stripe', refuse: (key: Mac.Key) => Effect.flip(Stripe.scheme.loadVerifier([key])) },
])(
    'refuses an HMAC-SHA1 key in the SHA-256 $label scheme',
    Effect.fnUntraced(function* ({ refuse }) {
        const key = yield* Mac.key(Mac.hmacSha1, encoder.encode('wrong-algorithm'));
        assert.strictEqual((yield* refuse(key))._tag, 'CryptoError');
    }, Effect.provide(layer)),
);

it.effect(
    'refuses a shared secret in an asymmetric scheme',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(HeaderScheme.standardAsymmetric('ep_valid').loadVerifier([Redacted.make(standardSecret)]));
        assert.strictEqual(failure._tag, 'CryptoError');
    }, Effect.provide(layer)),
);

// --- [TOKENS]

it.effect.each([
    { provider: 'Bearer (RFC 6750 §2.1)', scheme: HeaderScheme.bearer, secret: 'bearer-fixture-token', headers: { authorization: 'Bearer bearer-fixture-token' } },
    { provider: 'GitLab legacy secret token (https://docs.gitlab.com/user/project/integrations/webhooks/)', scheme: HeaderScheme.token('x-gitlab-token', { id: { header: 'x-gitlab-event-uuid' } }), secret: 'gitlab-fixture-token', headers: { 'x-gitlab-token': 'gitlab-fixture-token', 'x-gitlab-event-uuid': providerId } },
])(
    '$provider sends and accepts the documented token header',
    Effect.fnUntraced(function* ({ scheme, secret, headers }) {
        const key = Redacted.make(secret);
        const [{ sign }, { verify }] = yield* Effect.all([scheme.loadSigner([key]), scheme.loadVerifier([key])]);
        const body = postBytes(providerBody);
        assert.include((yield* sign(body, { nonce: providerId })).headers, headers);
        yield* body.pipe(HttpClientRequest.setHeaders(headers), HttpServerRequest.fromClientRequest, verify);
        const unsigned = yield* Effect.flip(verify(HttpServerRequest.fromClientRequest(body)));
        assertInstanceOf(unsigned, HttpError);
        assert.strictEqual(unsigned.reason._tag, 'Unsigned');
    }, Effect.provide(layer)),
);

it.effect.each([
    { name: 'case-insensitive authorization scheme', request: HttpClientRequest.setHeader('authorization', 'bearer bearer-fixture-token'), credentialInUrl: false },
    { name: 'absolute query URI (RFC 6750 §2.3)', request: HttpClientRequest.setUrl('https://hooks.example.com/in?access_token=bearer-fixture-token'), credentialInUrl: true },
    { name: 'origin-relative query URI', request: HttpClientRequest.setUrl('/in?access_token=bearer-fixture-token'), credentialInUrl: true },
])(
    'accepts Bearer $name with credentialInUrl=$credentialInUrl',
    Effect.fnUntraced(function* ({ request, credentialInUrl }) {
        const { verify } = yield* HeaderScheme.bearer.loadVerifier([Redacted.make('bearer-fixture-token')]);
        const verified = yield* verify(HttpServerRequest.fromClientRequest(request(postBytes(providerBody))));
        assert.strictEqual(verified.credentialInUrl, credentialInUrl);
    }, Effect.provide(layer)),
);

it.effect.each([
    { name: 'empty authorization token', request: HttpClientRequest.setHeader('authorization', 'Bearer '), reason: 'Mismatch' },
    { name: 'wrong authorization token', request: HttpClientRequest.setHeader('authorization', 'Bearer wrong'), reason: 'Mismatch' },
    { name: 'empty query token', request: HttpClientRequest.setUrl('https://hooks.example.com/in?access_token='), reason: 'Unsigned' },
])(
    'refuses Bearer $name as $reason',
    Effect.fnUntraced(function* ({ request, reason }) {
        const { verify } = yield* HeaderScheme.bearer.loadVerifier([Redacted.make('bearer-fixture-token')]);
        const failure = yield* Effect.flip(verify(HttpServerRequest.fromClientRequest(request(postBytes(providerBody)))));
        assertInstanceOf(failure, HttpError);
        assert.strictEqual(failure.reason._tag, reason);
    }, Effect.provide(layer)),
);

// --- [ENDPOINTS]

it.each(['', 'ep.with.dot'])('refuses %j as an asymmetric endpoint id', (endpointName) => {
    assert.throws(() => {
        HeaderScheme.standardAsymmetric(endpointName);
    }, Cause.IllegalArgumentError);
});

it.live(
    'exchanges asymmetric v2a signatures with the reference Standard Webhooks library',
    Effect.fnUntraced(function* () {
        const { privateKey, publicKey } = yield* HeaderScheme.generateKeyPair();
        const scheme = HeaderScheme.standardAsymmetric(endpointId);
        const [{ sign }, { verify }] = yield* Effect.all([scheme.loadSigner([privateKey]), scheme.loadVerifier([Redacted.make(publicKey)])]);
        const request = postBytes(encoder.encode(standardBody));
        const signedRequest = yield* sign(request, { nonce: standardId });
        assert.deepStrictEqual(new WebhookAsymmetric(endpointId, [publicKey]).verify(standardBody, { ...signedRequest.headers }), { test: 2_432_232_314 });
        const now = yield* DateTime.now;
        const theirs = new WebhookAsymmetricSigner(Redacted.value(privateKey)).sign(endpointId, standardId, DateTime.toDate(now), standardBody);
        yield* verify(request.pipe(HttpClientRequest.setHeaders({ 'webhook-id': standardId, 'webhook-timestamp': `${DateTime.toEpochSeconds(now)}`, 'webhook-signature': theirs }), HttpServerRequest.fromClientRequest));
    }, Effect.provide(layer)),
);

it.effect(
    'answers endpoint challenges as the reference Standard Webhooks library does',
    Effect.fnUntraced(function* () {
        const [secret, { publicKey }] = yield* Effect.all([HeaderScheme.generateSecret(), HeaderScheme.generateKeyPair()]);
        const verifiers = yield* Effect.all([HeaderScheme.standard.loadVerifier([secret]), HeaderScheme.standardAsymmetric(endpointId).loadVerifier([Redacted.make(publicKey)])]);
        const answers = yield* Effect.forEach(verifiers, ({ answerChallenge }) => answerChallenge?.('challenge-token') ?? Effect.undefined);
        assert.deepStrictEqual(answers, [new Webhook(Redacted.value(secret)).endpointVerificationResponse('challenge-token'), new WebhookAsymmetric(endpointId, [publicKey]).endpointVerificationResponse('challenge-token')]);
    }, Effect.provide(layer)),
);
