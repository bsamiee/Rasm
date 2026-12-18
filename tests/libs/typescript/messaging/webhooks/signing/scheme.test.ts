import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Bytes, Cause, DateTime, Duration, Effect, Option, Redacted, Schema } from 'effect';
import { Mac, Signature } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';
import { Webhook, WebhookAsymmetric, WebhookAsymmetricSigner } from 'standardwebhooks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const url = 'https://hooks.example.com/in';
const tolerance = Duration.minutes(5);
const label = /sha256|\bv1a?\b/v;
const tail = /.{4}$/v;
const standardSecret = 'whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw';
const standardForeign = 'whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD';
const standardId = 'msg_p5jXN8AQM9LWM0D4loKWxJek';
const standardAt = 1_614_265_330;
const standardBody = '{"test": 2432232314}';
const standardSigned = 'v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=';
const ed25519Private = 'whsk_nWGxne/9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A=';
const ed25519Public = 'whpk_11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=';
const ed25519Foreign = 'whsk_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const providerBody = '{"fixture": "café", "count": 17}\n';
const providerAt = 1_731_705_121;
const providerId = 'fixture-message-17';
const endpointId = 'ep_interoperability_1';

// --- [OPERATIONS] ----------------------------------------------------------------------

const postBytes = (bytes: Uint8Array) => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(bytes, 'application/json'));
const crowdStandard = (signed: string) => `v1,AAAA v9,BBBB ${signed} v1,CCCC`;
const crowdKeyed = (signed: string) => `${signed.replace(',', ',v1=00ff,v0=abcd,')},v1=abcd`;
const asSigning = <K extends { readonly _tag: 'Signing' | 'Verifying' }, E, R>(loaded: Effect.Effect<K, E, R>) =>
    Effect.filterOrFail(
        loaded,
        (key): key is Extract<K, { readonly _tag: 'Signing' }> => key._tag === 'Signing',
        () => new Cause.IllegalArgumentError('expected Signing key'),
    ).pipe(Effect.orDie);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    {
        name: 'Standard Webhooks HMAC-SHA256',
        source: 'https://github.com/standard-webhooks/standard-webhooks/blob/main/libraries/javascript/src/webhook.test.ts',
        scheme: Scheme.standard,
        secret: standardSecret,
        verifyKey: standardSecret,
        foreign: standardForeign,
        id: standardId,
        at: standardAt,
        bytes: encoder.encode(standardBody),
        signed: standardSigned,
        crowded: crowdStandard,
    },
    {
        name: 'Standard Webhooks raw 256-byte binary payload',
        source: 'Standard Webhooks v1 HMAC-SHA256 over bytes 0x00..0xff',
        scheme: Scheme.standard,
        secret: standardSecret,
        verifyKey: standardSecret,
        foreign: standardForeign,
        id: standardId,
        at: standardAt,
        bytes: Uint8Array.from({ length: 256 }, (_, index) => index),
        signed: 'v1,sEcZ042G8Crqgxbybb3y0eDxQR3TcfYsk11I1XULhSI=',
        crowded: crowdStandard,
    },
    {
        name: 'Standard Webhooks Ed25519 v1a (RFC 8032 §7.1 test key)',
        source: 'RFC 8032 §7.1 / Standard Webhooks v1a',
        scheme: Scheme.standard,
        secret: ed25519Private,
        verifyKey: ed25519Public,
        foreign: ed25519Foreign,
        id: standardId,
        at: standardAt,
        bytes: encoder.encode(standardBody),
        signed: 'v1a,fldxM4gAKugP6nnt1hdz3sgGfZ6d99nzrMFnZOELIxbzEHoVmAb2ADpkJK7zgPePmPsle0zV9jSeGlHFG2NVAw==',
        crowded: crowdStandard,
    },
    {
        name: 'Svix',
        source: 'https://docs.svix.com/receiving/verifying-payloads/how-manual',
        scheme: Scheme.svix,
        secret: 'whsec_plJ3nmyCDGBKInavdOK15jsl',
        verifyKey: 'whsec_plJ3nmyCDGBKInavdOK15jsl',
        foreign: standardForeign,
        id: 'msg_loFOjxBNrRLzqYUf',
        at: 1_731_705_121,
        bytes: encoder.encode('{"event_type":"ping","data":{"success":true}}'),
        signed: 'v1,rAvfW3dJ/X/qxhsaXPOyyCGmRKsaKWcsNccKXlIktD0=',
        crowded: crowdStandard,
    },
    {
        name: 'GitHub',
        source: 'https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries',
        scheme: Scheme.github,
        secret: "It's a Secret to Everybody",
        verifyKey: "It's a Secret to Everybody",
        foreign: standardForeign,
        id: standardId,
        at: standardAt,
        bytes: encoder.encode('Hello, World!'),
        signed: 'sha256=757107ea0eb2509fc211221cce984b8a37570b6d7586c22c46f4379c8b043e17',
        crowded: (signed: string) => `sha256=00ff,${signed},sha256=abcd`,
    },
    {
        name: 'Tailscale',
        source: 'https://tailscale.com/kb/1213/webhooks',
        scheme: Scheme.tailscale,
        secret: 'tskey-webhook-kExample1CNTRL-0123456789abcdef',
        verifyKey: 'tskey-webhook-kExample1CNTRL-0123456789abcdef',
        foreign: standardForeign,
        id: standardId,
        at: 1_663_781_880,
        bytes: encoder.encode('[{"timestamp":"2022-09-21T13:37:51.658918-04:00","version":1,"type":"test","tailnet":"example.com","message":"This is a test event","data":null}]'),
        signed: 't=1663781880,v1=1d3b2cdcad5c8c64af84284e332b174a087ebf35d68a417c46371ec97574d3f5',
        crowded: crowdKeyed,
    },
    {
        name: 'Stripe',
        source: 'https://docs.stripe.com/webhooks/signature',
        scheme: Scheme.stripe,
        secret: 'whsec_stripeexamplesecret',
        verifyKey: 'whsec_stripeexamplesecret',
        foreign: standardForeign,
        id: standardId,
        at: 1_492_774_577,
        bytes: encoder.encode('{"id":"evt_1","object":"event"}'),
        signed: 't=1492774577,v1=3c9d0dd9cf25b86ddd4ce4a4d6adbf58ea11e924b829fd7d28481310f7411b9e',
        crowded: crowdKeyed,
    },
])(
    'signs and verifies $name ($source) and refuses tampered, forged, or unsigned requests',
    Effect.fnUntraced(function* ({ scheme, secret, verifyKey, foreign, id, at, bytes, signed, crowded }) {
        const [signingKey, verifyingKey, foreignKey] = yield* Effect.all([asSigning(scheme.loadKey(Redacted.make(secret))), scheme.loadKey(Redacted.make(verifyKey)), asSigning(scheme.loadKey(Redacted.make(foreign)))]);
        yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
        const [ours, forged] = yield* Effect.all([scheme.sign([signingKey], postBytes(bytes), { nonce: id }), scheme.sign([foreignKey], postBytes(bytes), { nonce: id })]);
        assertSome(Headers.get(ours.headers, scheme.signatureHeader), signed);
        const verify = (request: HttpClientRequest.HttpClientRequest) => scheme.verify([verifyingKey], HttpServerRequest.fromClientRequest(request), tolerance);
        yield* verify(ours);
        yield* ours.pipe(HttpClientRequest.setHeader(scheme.signatureHeader, crowded(signed)), verify);
        const failures = yield* Effect.forEach(
            [
                HttpClientRequest.bodyUint8Array(ours, bytes.subarray(1), 'application/json'),
                HttpClientRequest.setHeader(ours, scheme.signatureHeader, crowded(signed.replace(tail, ''))),
                HttpClientRequest.setHeader(ours, scheme.signatureHeader, signed.replace(label, 'v9')),
                forged,
                HttpClientRequest.removeHeader(ours, scheme.signatureHeader),
            ],
            (bad) =>
                bad.pipe(
                    verify,
                    Effect.flip,
                    Effect.map((error) => (error._tag === 'HttpSecurityError' ? error.reason._tag : error._tag)),
                ),
        );
        assert.deepStrictEqual(failures, ['Mismatch', 'Mismatch', 'Mismatch', 'Mismatch', 'Unsigned']);
    }, Effect.provide(layer)),
);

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
        const key = yield* asSigning(Scheme.standard.loadKey(Redacted.make(standardSecret)));
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signed = yield* Scheme.standard.sign([key], postBytes(encoder.encode(standardBody)), { nonce: standardId });
        const failure = yield* Effect.flip(Scheme.standard.verify([key], HttpServerRequest.fromClientRequest(change(signed)), tolerance));
        assertInstanceOf(failure, HttpSecurityError);
        assert.deepStrictEqual([failure.reason._tag, failure.subject], [reason, subject]);
    }, Effect.provide(layer)),
);

it.effect(
    'ignores malformed signature entries before a valid standard signature',
    Effect.fnUntraced(function* () {
        const key = yield* asSigning(Scheme.standard.loadKey(Redacted.make(standardSecret)));
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signed = yield* Scheme.standard.sign([key], postBytes(encoder.encode(standardBody)), { nonce: standardId });
        const mixed = HttpClientRequest.setHeader(signed, 'webhook-signature', `v1 v1,not-base64! ${standardSigned}`);
        assert.deepStrictEqual(yield* Scheme.standard.verify([key], HttpServerRequest.fromClientRequest(mixed), tolerance), { parameters: { nonce: standardId }, queryAuth: false });
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'a signing secret of no bytes', refusal: Effect.flip(Scheme.standard.loadKey(Redacted.make('whsec_'))) },
    { label: 'an empty token', refusal: Effect.flip(Scheme.bearer.loadKey(Redacted.make(''))) },
])(
    'refuses $label',
    Effect.fnUntraced(function* ({ refusal }) {
        assert.strictEqual((yield* refusal)._tag, 'CryptoError');
    }, Effect.provide(layer)),
);

it.effect(
    'verifies with a standard secret given without its prefix',
    Effect.fnUntraced(function* () {
        const key = yield* Scheme.standard.loadKey(Redacted.make(standardSecret.slice('whsec_'.length)));
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const signed = postBytes(encoder.encode(standardBody)).pipe(HttpClientRequest.setHeaders({ 'webhook-id': standardId, 'webhook-timestamp': `${standardAt}`, 'webhook-signature': standardSigned }));
        assert.deepStrictEqual(yield* Scheme.standard.verify([key], HttpServerRequest.fromClientRequest(signed), tolerance), { parameters: { nonce: standardId }, queryAuth: false });
    }, Effect.provide(layer)),
);

it.effect(
    'signs only the bytes of a view into a larger buffer',
    Effect.fnUntraced(function* () {
        const key = yield* asSigning(Scheme.standard.loadKey(Redacted.make(standardSecret)));
        yield* Duration.seconds(standardAt).pipe(Duration.toMillis, TestClock.setTime);
        const view = encoder.encode(`--${standardBody}--`).subarray(2, -2);
        const signed = yield* Scheme.standard.sign([key], postBytes(view), { nonce: standardId });
        assertSome(Headers.get(signed.headers, 'webhook-signature'), standardSigned);
    }, Effect.provide(layer)),
);

it.effect(
    'signs a UTF-8 BOM as raw payload bytes so stripping it breaks verification',
    Effect.fnUntraced(function* () {
        const key = yield* asSigning(Scheme.standard.loadKey(Redacted.make(standardSecret)));
        const plain = encoder.encode(standardBody);
        const marked = yield* Scheme.standard.sign([key], postBytes(Bytes.concat([encoder.encode('\uFEFF'), plain])), { nonce: standardId });
        yield* Scheme.standard.verify([key], HttpServerRequest.fromClientRequest(marked), tolerance);
        const stripped = yield* marked.pipe(HttpClientRequest.bodyUint8Array(plain, 'application/json'), HttpServerRequest.fromClientRequest, (req) => Scheme.standard.verify([key], req, tolerance), Effect.flip);
        assertInstanceOf(stripped, HttpSecurityError);
        assert.strictEqual(stripped.reason._tag, 'Mismatch');
    }, Effect.provide(layer)),
);

it.effect(
    'keeps Base64 padding in schemes that separate entries with an equals sign',
    Effect.fnUntraced(function* () {
        const padded = new Scheme({ ...Scheme.tailscale, encoding: Base64 });
        const key = yield* padded.loadKey(Redacted.make('tskey-webhook-kExample1CNTRL-0123456789abcdef'));
        const bytes = encoder.encode('[{"type":"test"}]');
        const signed = yield* padded.sign([key], postBytes(bytes), { nonce: 'msg_1' });
        assert.match(Option.getOrThrow(Headers.get(signed.headers, padded.signatureHeader)), /^t=0,v1=[\d+\/A-Za-z]{43}=$/v);
        yield* padded.verify([key], HttpServerRequest.fromClientRequest(signed), tolerance);
    }, Effect.provide(layer)),
);

it.effect.each([
    { provider: 'Shopify', source: 'https://shopify.dev/docs/apps/build/webhooks/verify-deliveries', scheme: Scheme.shopify, secret: 'shopify-fixture-secret', headers: { 'x-shopify-hmac-sha256': 'Wwdzc0FbYx/va83gNIp16P/cfL2n9ruTgHTrEbNAdKs=', 'x-shopify-webhook-id': providerId } },
    { provider: 'Linear', source: 'https://linear.app/developers/webhooks', scheme: Scheme.linear, secret: 'linear-fixture-secret', headers: { 'linear-signature': '2f8daf4f1019f6950247011e4042d7fc60f80d0032a30d46e6b7d40965874066', 'linear-delivery': providerId } },
    { provider: 'Paddle', source: 'https://developer.paddle.com/webhooks/about/signature-verification/', scheme: Scheme.paddle, secret: 'paddle-fixture-secret', headers: { 'paddle-signature': 'ts=1731705121;h1=cc331b159f8aff5d45336ba410d251837eb9f306dcc21e4fac21f436380cc5f0' } },
    {
        provider: 'Cloudflare Stream',
        source: 'https://developers.cloudflare.com/stream/manage-video-library/using-webhooks/',
        scheme: Scheme.cloudflareStream,
        secret: 'cloudflareStream-fixture-secret',
        headers: { 'webhook-signature': 'time=1731705121,sig1=df286776d26b3697ca9f41371b0858403682fea7840e1fea32bc1838682a3da0' },
    },
    { provider: 'Doppler', source: 'https://docs.doppler.com/docs/webhooks', scheme: Scheme.doppler, secret: 'doppler-fixture-secret', headers: { 'x-doppler-signature': 'sha256=a56fc3e00a5a207a108917f779d4c90bed82ecdf71d983b37b755e72fdaabb03' } },
    { provider: 'Pulumi', source: 'https://www.pulumi.com/docs/deployments/concepts/webhooks/', scheme: Scheme.pulumi, secret: 'pulumi-fixture-secret', headers: { 'pulumi-webhook-signature': 'ed561bc80ac06f67637f5c8992742e0b94333bd79af59de7932090f4eebfc668', 'pulumi-webhook-id': providerId } },
    { provider: 'Vercel', source: 'https://vercel.com/docs/webhooks/webhooks-api', scheme: Scheme.vercel, secret: 'vercel-fixture-secret', headers: { 'x-vercel-signature': '2c0ef393d6f40b68b82438971371e365de0de505' } },
])(
    '$provider matches an independent Python hmac known answer ($source)',
    Effect.fnUntraced(function* ({ scheme, secret, headers }) {
        yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
        const key = yield* scheme.loadKey(Redacted.make(secret));
        const body = postBytes(encoder.encode(providerBody));
        const ours = yield* scheme.sign([key], body, { nonce: providerId });
        const reference = HttpClientRequest.setHeaders(body, headers);
        assert.include(ours.headers, headers);
        yield* scheme.verify([key], HttpServerRequest.fromClientRequest(reference), tolerance);
        const changed = yield* reference.pipe(HttpClientRequest.bodyUint8Array(encoder.encode('{"fixture":"changed"}'), 'application/json'), HttpServerRequest.fromClientRequest, (req) => scheme.verify([key], req, tolerance), Effect.flip);
        assertInstanceOf(changed, HttpSecurityError);
        assert.strictEqual(changed.reason._tag, 'Mismatch');
    }, Effect.provide(layer)),
);

it.effect(
    'Slack matches its published form signature (https://docs.slack.dev/authentication/verifying-requests-from-slack/)',
    Effect.fnUntraced(function* () {
        const body =
            'token=xyzz0WbapA4vBCDEFasx0q6G&team_id=T1DC2JH3J&team_domain=testteamnow&channel_id=G8PSS9T3V&channel_name=foobar&user_id=U2CERLKJA&user_name=roadrunner&command=%2Fwebhook-collect&text=&response_url=https%3A%2F%2Fhooks.slack.com%2Fcommands%2FT1DC2JH3J%2F397700885554%2F96rGlfmibIGlgcZRskXaIFfN&trigger_id=398738663015.47445629121.803a0bc887a14d10d2c447fce8b6703c';
        const headers = { 'x-slack-request-timestamp': '1531420618', 'x-slack-signature': 'v0=a2114d57b48eac39b9ad189dd8316235a7b4a8d21a10bd27519666489c69b503' };
        yield* TestClock.setTime(1_531_420_618_000);
        const key = yield* Scheme.slack.loadKey(Redacted.make('8f742231b10e8888abcd99yyyzzz85a5'));
        const request = HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(encoder.encode(body), 'application/x-www-form-urlencoded'));
        const ours = yield* Scheme.slack.sign([key], request, { nonce: providerId });
        assert.include(ours.headers, headers);
        yield* Scheme.slack.verify([key], request.pipe(HttpClientRequest.setHeaders(headers), HttpServerRequest.fromClientRequest), tolerance);
    }, Effect.provide(layer)),
);

it.effect(
    'Paddle verifies horizontal whitespace between signature entries',
    Effect.fnUntraced(function* () {
        yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
        const key = yield* Scheme.paddle.loadKey(Redacted.make('paddle-fixture-secret'));
        const request = HttpClientRequest.setHeader(postBytes(encoder.encode(providerBody)), 'paddle-signature', 'ts=1731705121; h1=cc331b159f8aff5d45336ba410d251837eb9f306dcc21e4fac21f436380cc5f0');
        yield* Scheme.paddle.verify([key], HttpServerRequest.fromClientRequest(request), tolerance);
    }, Effect.provide(layer)),
);

it.effect(
    'Discord matches independent OpenSSL Ed25519 signature using the RFC 8032 section 7.1 test key (https://discord.com/developers/docs/interactions/overview)',
    Effect.fnUntraced(function* () {
        yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
        const privateKey = yield* Signature.privateKey(Signature.ed25519, yield* Effect.fromResult(Hex.decode('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60')));
        const signingKey = yield* asSigning(Scheme.discord.loadKey(privateKey));
        const verifyingKey = yield* Scheme.discord.loadKey(Redacted.make('d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a'));
        const body = postBytes(encoder.encode(providerBody));
        const headers = { 'x-signature-timestamp': '1731705121', 'x-signature-ed25519': '092b307f9717926a51d2761ac77b9ccca8c1bbf9f8784e1c06b180de3919c19df9447a2cb484452aeb8614dad1b8d2eb716190e94f886cc9f5510c255186b30f' };
        assert.include((yield* Scheme.discord.sign([signingKey], body, { nonce: providerId })).headers, headers);
        const reference = HttpClientRequest.setHeaders(body, headers);
        yield* Scheme.discord.verify([verifyingKey], HttpServerRequest.fromClientRequest(reference), tolerance);
        const changed = yield* reference.pipe(HttpClientRequest.bodyUint8Array(encoder.encode('{"fixture":"changed"}'), 'application/json'), HttpServerRequest.fromClientRequest, (req) => Scheme.discord.verify([verifyingKey], req, tolerance), Effect.flip);
        assertInstanceOf(changed, HttpSecurityError);
        assert.strictEqual(changed.reason._tag, 'Mismatch');
    }, Effect.provide(layer)),
);

it.effect.each([
    { provider: 'Bearer (RFC 6750 §2.1)', scheme: Scheme.bearer, secret: 'bearer-fixture-token', headers: { authorization: 'Bearer bearer-fixture-token' } },
    { provider: 'Cloudflare (https://developers.cloudflare.com/notifications/get-started/configure-webhooks/)', scheme: Scheme.cloudflare, secret: 'cloudflare-fixture-token', headers: { 'cf-webhook-auth': 'cloudflare-fixture-token' } },
    { provider: 'GitLab legacy secret token (https://docs.gitlab.com/user/project/integrations/webhooks/)', scheme: Scheme.gitlab, secret: 'gitlab-fixture-token', headers: { 'x-gitlab-token': 'gitlab-fixture-token', 'x-gitlab-event-uuid': providerId } },
])(
    '$provider sends and accepts the documented token header',
    Effect.fnUntraced(function* ({ scheme, secret, headers }) {
        const key = yield* scheme.loadKey(Redacted.make(secret));
        const body = postBytes(encoder.encode(providerBody));
        assert.include((yield* scheme.sign([key], body, { nonce: providerId })).headers, headers);
        yield* body.pipe(HttpClientRequest.setHeaders(headers), HttpServerRequest.fromClientRequest, (req) => scheme.verify([key], req, tolerance));
        const unsigned = yield* Effect.flip(scheme.verify([key], HttpServerRequest.fromClientRequest(body), tolerance));
        assertInstanceOf(unsigned, HttpSecurityError);
        assert.strictEqual(unsigned.reason._tag, 'Unsigned');
    }, Effect.provide(layer)),
);

it.effect.each([
    { name: 'case-insensitive authorization scheme', request: HttpClientRequest.setHeader('authorization', 'bearer bearer-fixture-token'), queryAuth: false },
    { name: 'absolute query URI (RFC 6750 §2.3)', request: HttpClientRequest.setUrl('https://hooks.example.com/in?access_token=bearer-fixture-token'), queryAuth: true },
    { name: 'origin-relative query URI', request: HttpClientRequest.setUrl('/in?access_token=bearer-fixture-token'), queryAuth: true },
])(
    'accepts Bearer $name with queryAuth=$queryAuth',
    Effect.fnUntraced(function* ({ request, queryAuth }) {
        const key = yield* Scheme.bearer.loadKey(Redacted.make('bearer-fixture-token'));
        const verified = yield* Scheme.bearer.verify([key], HttpServerRequest.fromClientRequest(request(postBytes(encoder.encode(providerBody)))), tolerance);
        assert.strictEqual(verified.queryAuth, queryAuth);
    }, Effect.provide(layer)),
);

it.effect.each([
    { name: 'empty authorization token', request: HttpClientRequest.setHeader('authorization', 'Bearer '), reason: 'Mismatch' },
    { name: 'wrong authorization token', request: HttpClientRequest.setHeader('authorization', 'Bearer wrong'), reason: 'Mismatch' },
    { name: 'empty query token', request: HttpClientRequest.setUrl('https://hooks.example.com/in?access_token='), reason: 'Unsigned' },
])(
    'refuses Bearer $name as $reason',
    Effect.fnUntraced(function* ({ request, reason }) {
        const key = yield* Scheme.bearer.loadKey(Redacted.make('bearer-fixture-token'));
        const failure = yield* Effect.flip(Scheme.bearer.verify([key], HttpServerRequest.fromClientRequest(request(postBytes(encoder.encode(providerBody)))), tolerance));
        assertInstanceOf(failure, HttpSecurityError);
        assert.strictEqual(failure.reason._tag, reason);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'standard', refuse: (key: Mac.Key) => Effect.flip(Scheme.standard.loadKey(key)) },
    { label: 'Stripe', refuse: (key: Mac.Key) => Effect.flip(Scheme.stripe.loadKey(key)) },
])(
    'refuses an HMAC-SHA1 key in the SHA-256 $label scheme',
    Effect.fnUntraced(function* ({ refuse }) {
        const key = yield* Mac.key(Mac.hmacSha1, encoder.encode('wrong-algorithm'));
        assert.strictEqual((yield* refuse(key))._tag, 'CryptoError');
    }, Effect.provide(layer)),
);

it.each(['', 'ep.with.dot'])('refuses %j as an asymmetric endpoint id', (refused) => {
    assert.throws(() => {
        Scheme.standardAsymmetric(refused);
    }, Cause.IllegalArgumentError);
});

it.effect(
    'refuses a shared secret in an asymmetric scheme',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Scheme.standardAsymmetric('ep_valid').loadKey(Redacted.make(standardSecret)));
        assert.strictEqual(failure._tag, 'CryptoError');
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'a scheme without challenges', refusal: Effect.flip(Scheme.github.signChallenge(Redacted.make('secret'), 'c')) },
    { label: 'a public key in the shared-secret scheme', refusal: Effect.flip(Scheme.standard.signChallenge(Redacted.make(ed25519Public), 'c')) },
])(
    'refuses to answer a challenge with $label',
    Effect.fnUntraced(function* ({ refusal }) {
        assert.strictEqual((yield* refusal)._tag, 'IllegalArgumentError');
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'no challenge response', headers: Headers.empty, reason: 'Unsigned' },
    { label: 'a wrong challenge response', headers: Headers.fromInput({ 'webhook-challenge-response': 'v1,wrong' }), reason: 'Mismatch' },
])(
    'refuses $label as $reason',
    Effect.fnUntraced(function* ({ headers, reason }) {
        const failure = yield* Effect.flip(Scheme.standard.verifyChallenge([Redacted.make(standardSecret)], 'c', headers));
        assertInstanceOf(failure, HttpSecurityError);
        assert.deepStrictEqual([failure.reason._tag, failure.subject], [reason, 'webhook-challenge-response']);
    }, Effect.provide(layer)),
);

it.live(
    'exchanges asymmetric v2a signatures with the reference Standard Webhooks library',
    Effect.fnUntraced(function* () {
        const { privateKey, publicKey } = yield* Scheme.generateKeyPair();
        const endpoint = Endpoint.make({ protocol: Scheme.standardAsymmetric(endpointId), payload: Schema.Json });
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [privateKey], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [Redacted.make(publicKey)] })]);
        const request = postBytes(encoder.encode(standardBody));
        const ours = yield* sender.sign(request, standardId);
        assert.deepStrictEqual(new WebhookAsymmetric(endpointId, [publicKey]).verify(standardBody, { ...ours.headers }), { test: 2_432_232_314 });
        const now = yield* DateTime.now;
        const theirs = new WebhookAsymmetricSigner(Redacted.value(privateKey)).sign(endpointId, standardId, DateTime.toDate(now), standardBody);
        const verified = yield* receiver.verify(request.pipe(HttpClientRequest.setHeaders({ 'webhook-id': standardId, 'webhook-timestamp': `${DateTime.toEpochSeconds(now)}`, 'webhook-signature': theirs }), HttpServerRequest.fromClientRequest));
        assert.deepStrictEqual(verified.event, { test: 2_432_232_314 });
    }, Effect.provide(layer)),
);

it.effect(
    'answers endpoint challenges as the reference Standard Webhooks library does',
    Effect.fnUntraced(function* () {
        const [secret, { publicKey }] = yield* Effect.all([Scheme.generateSecret(), Scheme.generateKeyPair()]);
        const answers = yield* Effect.all({ v1: Scheme.standard.signChallenge(secret, 'challenge-token'), v2a: Scheme.standardAsymmetric(endpointId).signChallenge(Redacted.make(publicKey), 'challenge-token') });
        assert.deepStrictEqual(answers, { v1: new Webhook(Redacted.value(secret)).endpointVerificationResponse('challenge-token'), v2a: new WebhookAsymmetric(endpointId, [publicKey]).endpointVerificationResponse('challenge-token') });
    }, Effect.provide(layer)),
);
