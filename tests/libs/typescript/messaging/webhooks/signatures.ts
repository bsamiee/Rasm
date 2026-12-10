import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { TwilioSignature } from '@rasm/webhooks/signing/twilio';
import { Bytes, Cause, DateTime, Duration, Effect, Function, type Layer, Option, Record, Redacted } from 'effect';
import { type Digest, Mac, type SecureRandom, Signature } from 'effect/crypto';
import { Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const standardwebhooks = await import('standardwebhooks');
const svix = await import('svix');
const { default: Stripe } = await import('stripe');
const octokit = await import('@octokit/webhooks-methods');
const label = /\bv1a?\b|sha256/u;
const tail = /.{4}$/u;
const providerBody = '{"fixture": "café", "count": 17}\n';
const providerAt = 1_731_705_121;
const providerId = 'fixture-message-17';
const twilioDocs = 'https://www.twilio.com/docs/usage/security';
const twilioUrl = 'https://hooks.example.com/twilio/sms';
const twilioJsonUrl = 'https://hooks.example.com/twilio/events?bodySHA256=a751a3b4031e2f8c35bd42267bb583f88a44cbcc7ffbf1083c78514fb94fdb78';
const twilioSecret = 'twilio-fixture-secret';

// --- [OPERATIONS] ----------------------------------------------------------------------

const form = (url: string, body: string, contentType = 'application/x-www-form-urlencoded') => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(Fixture.encoder.encode(body), contentType));

const references = {
    standardwebhooks: {
        scheme: Scheme.standard,
        secret: Fixture.vectors.standard.secret,
        exchange: Effect.fnUntraced(function* (ours: Headers.Headers, now: DateTime.Utc) {
            const reference = new standardwebhooks.Webhook(Fixture.vectors.standard.secret);
            const accepted = yield* Effect.as(Effect.try({ try: () => reference.verify(Fixture.vectors.standard.body, { ...ours }), catch: (cause) => new Cause.UnknownError(cause, 'standardwebhooks reference') }), true);
            return { accepted, theirs: { 'webhook-id': Fixture.vectors.standard.id, 'webhook-timestamp': `${DateTime.toEpochSeconds(now)}`, 'webhook-signature': reference.sign(Fixture.vectors.standard.id, DateTime.toDate(now), Fixture.vectors.standard.body) } };
        }),
    },
    svix: {
        scheme: Scheme.svix,
        secret: Fixture.vectors.svix.secret,
        exchange: Effect.fnUntraced(function* (ours: Headers.Headers, now: DateTime.Utc) {
            const reference = new svix.Webhook(Fixture.vectors.svix.secret);
            const accepted = yield* Effect.as(Effect.try({ try: () => reference.verify(Fixture.vectors.standard.body, { ...ours }), catch: (cause) => new Cause.UnknownError(cause, 'svix reference') }), true);
            return { accepted, theirs: { 'svix-id': Fixture.vectors.standard.id, 'svix-timestamp': `${DateTime.toEpochSeconds(now)}`, 'svix-signature': reference.sign(Fixture.vectors.standard.id, DateTime.toDate(now), Fixture.vectors.standard.body) } };
        }),
    },
    stripe: {
        scheme: Scheme.stripe,
        secret: Fixture.vectors.stripe.secret,
        exchange: Effect.fnUntraced(function* (ours: Headers.Headers, now: DateTime.Utc) {
            const header = yield* Effect.fromOption(Headers.get(ours, Scheme.stripe.signatureHeader));
            const accepted = yield* Effect.as(Effect.tryPromise({ try: () => Stripe.webhooks.constructEventAsync(Fixture.vectors.standard.body, header, Fixture.vectors.stripe.secret), catch: (cause) => new Cause.UnknownError(cause, 'stripe reference') }), true);
            return { accepted, theirs: { [Scheme.stripe.signatureHeader]: yield* Effect.promise(() => Stripe.webhooks.generateTestHeaderStringAsync({ payload: Fixture.vectors.standard.body, secret: Fixture.vectors.stripe.secret, timestamp: DateTime.toEpochSeconds(now) })) } };
        }),
    },
    '@octokit/webhooks-methods': {
        scheme: Scheme.github,
        secret: Fixture.vectors.octokit.secret,
        exchange: Effect.fnUntraced(function* (ours: Headers.Headers) {
            const header = yield* Effect.fromOption(Headers.get(ours, Scheme.github.signatureHeader));
            const [accepted, signed] = yield* Effect.all([Effect.promise(() => octokit.verify(Fixture.vectors.octokit.secret, Fixture.vectors.standard.body, header)), Effect.promise(() => octokit.sign(Fixture.vectors.octokit.secret, Fixture.vectors.standard.body))]);
            return { accepted, theirs: { [Scheme.github.signatureHeader]: signed } };
        }),
    },
};

const signatures = (crypto: Layer.Layer<Mac.Mac | Signature.Signature | Digest.Digest | SecureRandom.SecureRandom>) => {
    it.effect.each(Record.keys(Fixture.vectors))(
        'signs the known-answer vector of scheme row %s, verifies it among other signatures, and refuses tampered inputs',
        Effect.fnUntraced(function* (row) {
            const { scheme, secret, foreign, id, at, bytes, signed, crowded, accepted } = Fixture.vectors[row];
            const [{ sender, receiver }, stranger] = yield* Effect.all([Fixture.makePair(scheme, secret), Fixture.makeSender(scheme, foreign)]);
            yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
            const [ours, forged] = yield* Effect.all([sender.sign(Fixture.post(bytes), id), stranger.sign(Fixture.post(bytes), id)]);
            const tampered = Record.map({ crowded: crowded(signed), cut: crowded(signed.replace(tail, '')), relabelled: signed.replace(label, 'v9') }, (text) => HttpClientRequest.setHeader(ours, scheme.signatureHeader, text));
            const outcomes = yield* Effect.all(Record.map({ signed: ours, ...tampered, forged, unsigned: HttpClientRequest.removeHeader(ours, scheme.signatureHeader) }, (changed) => Fixture.verdict(receiver, changed)));
            const result = { header: Headers.get(ours.headers, scheme.signatureHeader), body: yield* Fixture.verdict(receiver, HttpClientRequest.bodyUint8Array(ours, bytes.subarray(1), 'application/json')), ...outcomes };
            assert.deepStrictEqual(result, { header: Option.some(signed), body: 'Mismatch', signed: accepted, crowded: accepted, cut: 'Mismatch', relabelled: 'Mismatch', forged: 'Mismatch', unsigned: 'Unsigned' });
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { label: 'no id header', change: HttpClientRequest.removeHeader('webhook-id'), expected: 'Unsigned' },
        { label: 'empty id header', change: HttpClientRequest.setHeader('webhook-id', ''), expected: 'Unsigned' },
        { label: 'no timestamp header', change: HttpClientRequest.removeHeader('webhook-timestamp'), expected: 'Unsigned' },
        { label: 'empty timestamp header', change: HttpClientRequest.setHeader('webhook-timestamp', ''), expected: 'Unsigned' },
        { label: 'out-of-range safe integer timestamp', change: HttpClientRequest.setHeader('webhook-timestamp', '9007199254740991'), expected: 'Unsigned' },
        { label: 'non-numeric timestamp', change: HttpClientRequest.setHeader('webhook-timestamp', 'hello'), expected: 'Unsigned' },
        { label: 'signature entry holding no value', change: HttpClientRequest.setHeader('webhook-signature', 'v1,'), expected: 'Mismatch' },
        { label: 'malformed signature entries before a valid one', change: HttpClientRequest.setHeader('webhook-signature', `v1 v1,not-base64! ${Fixture.vectors.standard.signed}`), expected: 'verified' },
    ])(
        'standard scheme: a request with $label verifies as $expected',
        Effect.fnUntraced(function* ({ change, expected }) {
            const { scheme, secret, id, at, bytes } = Fixture.vectors.standard;
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
            assert.strictEqual(yield* Fixture.verdict(receiver, change(yield* sender.sign(Fixture.post(bytes), id))), expected);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'standard scheme: refuses empty secret, verifies unprefixed secret, and signs only subarray bytes',
        Effect.fnUntraced(function* () {
            const { scheme, secret, id, at, bytes } = Fixture.vectors.binary;
            const [empty, { sender }] = yield* Effect.all([Effect.match(Fixture.makeReceiver(scheme, 'whsec_'), { onSuccess: Function.constant('built'), onFailure: ({ _tag }) => _tag }), Fixture.makePair(scheme, secret)]);
            yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
            const margin = Fixture.encoder.encode('--');
            const signed = yield* sender.sign(Fixture.post(Bytes.concat([margin, bytes, margin]).subarray(margin.length, margin.length + bytes.length)), id);
            const unprefixed = yield* Effect.flatMap(Fixture.makeReceiver(scheme, secret.slice('whsec_'.length)), (reader) => Fixture.verdict(reader, signed)).pipe(Effect.orElseSucceed(Function.constant('refused at construction')));
            assert.deepStrictEqual([empty, Headers.get(signed.headers, scheme.signatureHeader), unprefixed], ['CryptoError', Option.some(Fixture.vectors.binary.signed), Fixture.vectors.binary.accepted]);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'standard scheme: signs a UTF-8 BOM like any other byte, decodes JSON after it, and refuses invalid UTF-8 bytes',
        Effect.fnUntraced(function* () {
            const { scheme, secret, id, bytes } = Fixture.vectors.standard;
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            const [marked, invalid] = yield* Effect.all([sender.sign(Fixture.post(Bytes.concat([Fixture.encoder.encode('﻿'), bytes])), id), sender.sign(Fixture.post(Fixture.invalidUtf8Json), id)]);
            const outcomes = yield* Effect.all([
                Effect.match(receiver.verify(HttpServerRequest.fromClientRequest(marked)), { onSuccess: (delivery) => delivery.event, onFailure: ({ _tag }) => _tag }),
                Fixture.verdict(receiver, HttpClientRequest.bodyUint8Array(marked, bytes, 'application/json')),
                Fixture.verdict(receiver, invalid),
            ]);
            assert.deepStrictEqual(outcomes, [{ test: 2_432_232_314 }, 'Mismatch', 'SchemaError']);
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        {
            provider: 'Shopify',
            source: 'https://shopify.dev/docs/apps/build/webhooks/verify-deliveries',
            scheme: Scheme.shopify,
            secret: 'shopify-fixture-secret',
            headers: { 'x-shopify-hmac-sha256': 'Wwdzc0FbYx/va83gNIp16P/cfL2n9ruTgHTrEbNAdKs=', 'x-shopify-webhook-id': providerId },
        },
        {
            provider: 'Linear',
            source: 'https://linear.app/developers/webhooks',
            scheme: Scheme.linear,
            secret: 'linear-fixture-secret',
            headers: { 'linear-signature': '2f8daf4f1019f6950247011e4042d7fc60f80d0032a30d46e6b7d40965874066', 'linear-delivery': providerId },
        },
        {
            provider: 'Paddle',
            source: 'https://developer.paddle.com/webhooks/about/signature-verification/',
            scheme: Scheme.paddle,
            secret: 'paddle-fixture-secret',
            headers: { 'paddle-signature': 'ts=1731705121;h1=cc331b159f8aff5d45336ba410d251837eb9f306dcc21e4fac21f436380cc5f0' },
        },
        {
            provider: 'Cloudflare Stream',
            source: 'https://developers.cloudflare.com/stream/manage-video-library/using-webhooks/',
            scheme: Scheme.cloudflareStream,
            secret: 'cloudflareStream-fixture-secret',
            headers: { 'webhook-signature': 'time=1731705121,sig1=df286776d26b3697ca9f41371b0858403682fea7840e1fea32bc1838682a3da0' },
        },
        {
            provider: 'Doppler',
            source: 'https://docs.doppler.com/docs/webhooks',
            scheme: Scheme.doppler,
            secret: 'doppler-fixture-secret',
            headers: { 'x-doppler-signature': 'sha256=a56fc3e00a5a207a108917f779d4c90bed82ecdf71d983b37b755e72fdaabb03' },
        },
        {
            provider: 'Pulumi',
            source: 'https://www.pulumi.com/docs/deployments/concepts/webhooks/',
            scheme: Scheme.pulumi,
            secret: 'pulumi-fixture-secret',
            headers: { 'pulumi-webhook-signature': 'ed561bc80ac06f67637f5c8992742e0b94333bd79af59de7932090f4eebfc668', 'pulumi-webhook-id': providerId },
        },
        {
            provider: 'Vercel',
            source: 'https://vercel.com/docs/webhooks/webhooks-api',
            scheme: Scheme.vercel,
            secret: 'vercel-fixture-secret',
            headers: { 'x-vercel-signature': '2c0ef393d6f40b68b82438971371e365de0de505' },
        },
    ])(
        '$provider matches a constructed Python hmac known answer ($source)',
        Effect.fnUntraced(function* ({ scheme, secret, headers }) {
            yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            const body = Fixture.post(Fixture.encoder.encode(providerBody));
            const ours = yield* sender.sign(body, providerId);
            const reference = HttpClientRequest.setHeaders(body, headers);
            assert.include(ours.headers, headers);
            assert.strictEqual(yield* Fixture.verdict(receiver, reference), 'verified');
            assert.strictEqual(yield* Fixture.verdict(receiver, HttpClientRequest.bodyUint8Array(reference, Fixture.encoder.encode('{"fixture":"changed"}'), 'application/json')), 'Mismatch');
        }, Effect.provide(crypto)),
    );

    it.effect(
        'Slack matches its published form signature (https://docs.slack.dev/authentication/verifying-requests-from-slack/)',
        Effect.fnUntraced(function* () {
            const body =
                'token=xyzz0WbapA4vBCDEFasx0q6G&team_id=T1DC2JH3J&team_domain=testteamnow&channel_id=G8PSS9T3V&channel_name=foobar&user_id=U2CERLKJA&user_name=roadrunner&command=%2Fwebhook-collect&text=&response_url=https%3A%2F%2Fhooks.slack.com%2Fcommands%2FT1DC2JH3J%2F397700885554%2F96rGlfmibIGlgcZRskXaIFfN&trigger_id=398738663015.47445629121.803a0bc887a14d10d2c447fce8b6703c';
            const headers = { 'x-slack-request-timestamp': '1531420618', 'x-slack-signature': 'v0=a2114d57b48eac39b9ad189dd8316235a7b4a8d21a10bd27519666489c69b503' };
            yield* TestClock.setTime(1_531_420_618_000);
            const scheme = Scheme.slack;
            const key = yield* scheme.loadKey(Redacted.make('8f742231b10e8888abcd99yyyzzz85a5'));
            const request = form(Fixture.url, body);
            const ours = yield* scheme.sign([key], request, { nonce: providerId });
            assert.include(ours.headers, headers);
            assert.strictEqual(yield* Fixture.outcome(scheme.verify([key], request.pipe(HttpClientRequest.setHeaders(headers), HttpServerRequest.fromClientRequest), Fixture.tolerance)), 'verified');
        }, Effect.provide(crypto)),
    );

    it.effect(
        'Paddle verifies horizontal whitespace between signature entries',
        Effect.fnUntraced(function* () {
            yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
            const receiver = yield* Fixture.makeReceiver(Scheme.paddle, 'paddle-fixture-secret');
            const request = HttpClientRequest.setHeader(Fixture.post(Fixture.encoder.encode(providerBody)), 'paddle-signature', 'ts=1731705121; h1=cc331b159f8aff5d45336ba410d251837eb9f306dcc21e4fac21f436380cc5f0');
            assert.strictEqual(yield* Fixture.verdict(receiver, request), 'verified');
        }, Effect.provide(crypto)),
    );

    it.effect(
        'Discord matches constructed Node/OpenSSL Ed25519 signature using the RFC 8032 section 7.1 test key (https://discord.com/developers/docs/interactions/overview)',
        Effect.fnUntraced(function* () {
            yield* Duration.seconds(providerAt).pipe(Duration.toMillis, TestClock.setTime);
            const scheme = Scheme.discord;
            const privateKey = yield* Signature.privateKey(Signature.ed25519, yield* Effect.fromResult(Hex.decode('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60')));
            const endpoint = Fixture.makeEndpoint(scheme);
            const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [privateKey], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [Redacted.make('d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a')] })]);
            const body = Fixture.post(Fixture.encoder.encode(providerBody));
            const headers = {
                'x-signature-timestamp': '1731705121',
                'x-signature-ed25519': '092b307f9717926a51d2761ac77b9ccca8c1bbf9f8784e1c06b180de3919c19df9447a2cb484452aeb8614dad1b8d2eb716190e94f886cc9f5510c255186b30f',
            };
            assert.include((yield* sender.sign(body, providerId)).headers, headers);
            const reference = HttpClientRequest.setHeaders(body, headers);
            assert.strictEqual(yield* Fixture.verdict(receiver, reference), 'verified');
            assert.strictEqual(yield* Fixture.verdict(receiver, HttpClientRequest.bodyUint8Array(reference, Fixture.encoder.encode('{"fixture":"changed"}'), 'application/json')), 'Mismatch');
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { provider: 'Bearer (RFC 6750 §2.1)', scheme: Scheme.bearer, secret: 'bearer-fixture-token', headers: { authorization: 'Bearer bearer-fixture-token' } },
        { provider: 'Cloudflare (https://developers.cloudflare.com/notifications/get-started/configure-webhooks/)', scheme: Scheme.cloudflare, secret: 'cloudflare-fixture-token', headers: { 'cf-webhook-auth': 'cloudflare-fixture-token' } },
        { provider: 'GitLab legacy secret token (https://docs.gitlab.com/user/project/integrations/webhooks/)', scheme: Scheme.gitlab, secret: 'gitlab-fixture-token', headers: { 'x-gitlab-token': 'gitlab-fixture-token', 'x-gitlab-event-uuid': providerId } },
    ])(
        '$provider sends and accepts the documented token header',
        Effect.fnUntraced(function* ({ scheme, secret, headers }) {
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            const body = Fixture.post(Fixture.encoder.encode(providerBody));
            assert.include((yield* sender.sign(body, providerId)).headers, headers);
            assert.strictEqual(yield* Fixture.verdict(receiver, HttpClientRequest.setHeaders(body, headers)), 'verified');
            assert.strictEqual(yield* Fixture.verdict(receiver, body), 'Unsigned');
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { name: 'case-insensitive authorization scheme', request: HttpClientRequest.setHeader('authorization', 'bearer bearer-fixture-token'), expected: 'verified' },
        { name: 'empty authorization token', request: HttpClientRequest.setHeader('authorization', 'Bearer '), expected: 'Mismatch' },
        { name: 'wrong authorization token', request: HttpClientRequest.setHeader('authorization', 'Bearer wrong'), expected: 'Mismatch' },
        { name: 'absolute query URI (RFC 6750 §2.3)', request: HttpClientRequest.setUrl('https://hooks.example.com/in?access_token=bearer-fixture-token'), expected: 'verified' },
        { name: 'origin-relative query URI', request: HttpClientRequest.setUrl('/in?access_token=bearer-fixture-token'), expected: 'verified' },
        { name: 'empty query token', request: HttpClientRequest.setUrl('https://hooks.example.com/in?access_token='), expected: 'Unsigned' },
    ])(
        'Bearer: $name returns $expected',
        Effect.fnUntraced(function* ({ request, expected }) {
            const receiver = yield* Fixture.makeReceiver(Scheme.bearer, 'bearer-fixture-token');
            assert.strictEqual(yield* Fixture.verdict(receiver, request(Fixture.post(Fixture.encoder.encode(providerBody)))), expected);
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { scheme: Scheme.standard, name: 'standard', algorithm: Mac.hmacSha1 },
        { scheme: Scheme.stripe, name: 'Stripe', algorithm: Mac.hmacSha1 },
        { scheme: TwilioSignature.sha1, name: 'Twilio SHA1', algorithm: Mac.hmacSha256 },
    ])(
        '$name refuses a key of the wrong HMAC algorithm',
        Effect.fnUntraced(function* ({ scheme, algorithm }) {
            const key = yield* Mac.key(algorithm, Fixture.encoder.encode('fixture-wrong-algorithm'));
            const loaded = scheme.loadKey(key);
            const failure = yield* Effect.flip<Effect.Success<typeof loaded>, Effect.Error<typeof loaded>, Effect.Services<typeof loaded>>(loaded);
            assert.strictEqual(failure._tag, 'CryptoError');
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        {
            vector: 'published Twilio form',
            source: twilioDocs,
            secret: '12345',
            url: 'https://example.com/myapp.php?foo=1&bar=2',
            body: 'Digits=1234&To=%2B18005551212&From=%2B14158675310&Caller=%2B14158675310&CallSid=CA1234567890ABCDE',
            canonical: 'CallSid=CA1234567890ABCDE&Caller=%2B14158675310&Digits=1234&From=%2B14158675310&To=%2B18005551212',
            signature: 'L/OH5YylLD5NRKLltdqwSvS0BnU=',
        },
        {
            vector: 'constructed Python hmac form with sorted unique repeated values',
            source: 'https://github.com/twilio/twilio-node/blob/main/src/webhooks/webhooks.ts',
            secret: twilioSecret,
            url: twilioUrl,
            body: 'b=2&a=3&a=1&a=3',
            canonical: 'a=1&a=3&b=2',
            signature: 'HD9XlNXNHotGT3tLiDo9Ra7+tK8=',
        },
        {
            vector: 'constructed Python hmac form with question mark in first field name',
            source: 'https://url.spec.whatwg.org/#concept-urlencoded-parser',
            secret: twilioSecret,
            url: `${twilioUrl}?a=1`,
            body: '?alpha=13&z=2',
            canonical: '%3Falpha=13&z=2',
            signature: 'Tx/NDTnhmxoxuIuxe3Ha9FClAyY=',
        },
    ])(
        'Twilio matches the $vector vector ($source)',
        Effect.fnUntraced(function* ({ secret, url, body, canonical, signature }) {
            const protocol = TwilioSignature.sha1;
            const key = yield* protocol.loadKey(Redacted.make(secret));
            const signed = yield* protocol.sign([key], form(url, body, 'application/x-www-form-urlencoded; charset=utf-8'));
            const reference = HttpClientRequest.setHeader(form(url, canonical), 'x-twilio-signature', signature);
            assert.deepStrictEqual(Headers.get(signed.headers, 'x-twilio-signature'), Option.some(signature));
            assert.strictEqual(yield* Fixture.outcome(protocol.verify([key], HttpServerRequest.fromClientRequest(reference))), 'verified');
        }, Effect.provide(crypto)),
    );

    it.effect(
        'Twilio form rejects changed and invalid UTF-8 bodies against a fixed independent signature',
        Effect.fnUntraced(function* () {
            const protocol = TwilioSignature.sha1;
            const key = yield* protocol.loadKey(Redacted.make(twilioSecret));
            const headers = { 'x-twilio-signature': 'HD9XlNXNHotGT3tLiDo9Ra7+tK8=' };
            const changed = HttpClientRequest.setHeaders(form(twilioUrl, 'a=1&a=4&b=2'), headers);
            const invalid = HttpClientRequest.bodyUint8Array(changed, Fixture.invalidUtf8Json, 'application/x-www-form-urlencoded');
            const results = yield* Effect.forEach([changed, invalid], (request) => Fixture.outcome(protocol.verify([key], HttpServerRequest.fromClientRequest(request))));
            assert.deepStrictEqual(results, ['Mismatch', 'Mismatch']);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'Twilio excludes the URL fragment when signing a GET (constructed Python hmac URL-only vector)',
        Effect.fnUntraced(function* () {
            const protocol = TwilioSignature.sha1;
            const key = yield* protocol.loadKey(Redacted.make(twilioSecret));
            const request = HttpClientRequest.get(`${twilioUrl}?foo=1`);
            const signature = 'j6HjpnDXSY8aXEnYAqcCca8lMK4=';
            assert.deepStrictEqual(Headers.get((yield* protocol.sign([key], HttpClientRequest.setHash(request, 'local-fragment'))).headers, 'x-twilio-signature'), Option.some(signature));
            assert.strictEqual(yield* Fixture.outcome(protocol.verify([key], request.pipe(HttpClientRequest.setHeader('x-twilio-signature', signature), HttpServerRequest.fromClientRequest))), 'verified');
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { protocol: TwilioSignature.sha1, name: 'documented HMAC-SHA1', signature: 'zwuhMYqAZk4xAAD3XtrpNUDOE6M=' },
        { protocol: TwilioSignature.sha256, name: 'library HMAC-SHA256 variant', signature: 'TQUjxrRFiTb8eeMIIoINyWunuJwyY9HCS/Dl/kiFVQE=' },
    ])(
        `Twilio JSON $name matches a constructed Python hmac and hashlib bodySHA256 vector (${twilioDocs})`,
        Effect.fnUntraced(function* ({ protocol, signature }) {
            const key = yield* protocol.loadKey(Redacted.make(twilioSecret));
            const request = Fixture.post(Fixture.encoder.encode(providerBody), twilioJsonUrl);
            const reference = HttpClientRequest.setHeader(request, 'x-twilio-signature', signature);
            assert.deepStrictEqual(Headers.get((yield* protocol.sign([key], request)).headers, 'x-twilio-signature'), Option.some(signature));
            assert.strictEqual(yield* Fixture.outcome(protocol.verify([key], HttpServerRequest.fromClientRequest(reference))), 'verified');
            const changed = HttpClientRequest.bodyUint8Array(reference, Fixture.encoder.encode('{"other":1}'), 'application/json');
            assert.strictEqual(yield* Fixture.outcome(protocol.verify([key], HttpServerRequest.fromClientRequest(changed))), 'Mismatch');
            assert.strictEqual(yield* Fixture.outcome(protocol.verify([key], HttpServerRequest.fromClientRequest(request))), 'Unsigned');
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { name: 'missing SHA256 body digest', request: Fixture.post(Fixture.encoder.encode(providerBody), 'https://hooks.example.com/twilio/events') },
        { name: 'body does not match URL digest', request: Fixture.post(Fixture.encoder.encode('{"other":1}'), twilioJsonUrl) },
        { name: 'ambiguous repeated body digest', request: Fixture.post(Fixture.encoder.encode(providerBody), `${twilioJsonUrl}&bodySHA256=a751a3b4031e2f8c35bd42267bb583f88a44cbcc7ffbf1083c78514fb94fdb78`) },
    ])(
        'Twilio refuses to sign JSON with $name',
        Effect.fnUntraced(function* ({ request }) {
            const key = yield* TwilioSignature.sha1.loadKey(Redacted.make(twilioSecret));
            assert.strictEqual((yield* Effect.flip(TwilioSignature.sha1.sign([key], request)))._tag, 'IllegalArgumentError');
        }, Effect.provide(crypto)),
    );

    it.live(
        'interoperates with standardwebhooks@1.4.1 for v2a asymmetric signatures and endpoint verification challenges',
        Effect.fnUntraced(function* () {
            const endpointId = 'ep_interoperability_1';
            const scheme = Scheme.standardAsymmetric(endpointId);
            const { privateKey, publicKey } = yield* Scheme.generateKeyPair();
            const generatedSecret = yield* Scheme.generateSecret();
            const now = yield* DateTime.now;
            const body = Fixture.encoder.encode(Fixture.vectors.standard.body);
            const endpoint = Fixture.makeEndpoint(scheme);
            const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [privateKey], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [Redacted.make(publicKey)] })]);
            const ours = yield* sender.sign(Fixture.post(body), Fixture.vectors.standard.id);
            const refVerifier = new standardwebhooks.WebhookAsymmetric(endpointId, [publicKey]);
            const refSigner = new standardwebhooks.WebhookAsymmetricSigner(Redacted.value(privateKey));
            const refVerified = refVerifier.verify(Fixture.vectors.standard.body, { ...ours.headers });
            const refSig = refSigner.sign(endpointId, Fixture.vectors.standard.id, DateTime.toDate(now), Fixture.vectors.standard.body);
            const fromRef = yield* receiver.verify(Fixture.post(body).pipe(HttpClientRequest.setHeaders({ 'webhook-id': Fixture.vectors.standard.id, 'webhook-timestamp': `${DateTime.toEpochSeconds(now)}`, 'webhook-signature': refSig }), HttpServerRequest.fromClientRequest));
            const challenge = 'challenge-token-2026';
            const symRef = new standardwebhooks.Webhook(Redacted.value(generatedSecret));
            const v1Ours = yield* Scheme.standard.signChallenge(generatedSecret, challenge);
            const v2aOurs = yield* scheme.signChallenge(Redacted.make(publicKey), challenge);
            symRef.verifyEndpointVerificationResponse(challenge, v1Ours);
            refVerifier.verifyEndpointVerificationResponse(challenge, v2aOurs);
            yield* Scheme.standard.verifyChallenge([generatedSecret], challenge, Headers.fromInput({ 'webhook-challenge-response': symRef.endpointVerificationResponse(challenge) }));
            yield* scheme.verifyChallenge([Redacted.make(publicKey)], challenge, Headers.fromInput({ 'webhook-challenge-response': refVerifier.endpointVerificationResponse(challenge) }));
            assert.deepStrictEqual([refVerified, fromRef.event], [{ test: 2_432_232_314 }, { test: 2_432_232_314 }]);
        }, Effect.provide(crypto)),
    );

    it.live.each(Record.keys(references))(
        'exchanges signatures with the %s reference library',
        Effect.fnUntraced(function* (name) {
            const { scheme, secret, exchange } = references[name];
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            const now = yield* DateTime.now;
            const body = Fixture.post(Fixture.encoder.encode(Fixture.vectors.standard.body));
            const { accepted, theirs } = yield* exchange((yield* sender.sign(body, Fixture.vectors.standard.id)).headers, now);
            const { event } = yield* receiver.verify(body.pipe(HttpClientRequest.setHeaders(theirs), HttpServerRequest.fromClientRequest));
            assert.deepStrictEqual([accepted, event], [true, { test: 2_432_232_314 }]);
        }, Effect.provide(crypto)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { signatures };
