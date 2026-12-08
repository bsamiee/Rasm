import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { TwilioSignature } from '@rasm/webhooks/signing/twilio';
import { Bytes, Cause, DateTime, Duration, Effect, Function, type Layer, Option, Record, Redacted, Schema } from 'effect';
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

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        { label: 'an empty id header', change: HttpClientRequest.setHeader('webhook-id', ''), expected: 'Unsigned' },
        { label: 'no timestamp header', change: HttpClientRequest.removeHeader('webhook-timestamp'), expected: 'Unsigned' },
        { label: 'an empty timestamp header', change: HttpClientRequest.setHeader('webhook-timestamp', ''), expected: 'Unsigned' },
        { label: 'an out-of-range safe integer timestamp', change: HttpClientRequest.setHeader('webhook-timestamp', '9007199254740991'), expected: 'Unsigned' },
        { label: 'a timestamp that is no number', change: HttpClientRequest.setHeader('webhook-timestamp', 'hello'), expected: 'Unsigned' },
        { label: 'a signature entry holding no value', change: HttpClientRequest.setHeader('webhook-signature', 'v1,'), expected: 'Mismatch' },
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
        'standard scheme: refuses empty secret, verifies unprefixed secret, and signs subarray bytes alone',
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

    it.effect(
        'signs and verifies slack, shopify, linear, and discord schemes across WebCrypto and NodeCrypto',
        Effect.fnUntraced(function* () {
            const body = Fixture.post(Fixture.encoder.encode(Fixture.vectors.standard.body));
            yield* Duration.seconds(Fixture.vectors.standard.at).pipe(Duration.toMillis, TestClock.setTime);
            const [slack, shopify, linear] = yield* Effect.all([Fixture.makePair(Scheme.slack, 'slack_signing_secret'), Fixture.makePair(Scheme.shopify, 'shopify_secret'), Fixture.makePair(Scheme.linear, 'linear_secret')]);
            const [slackSigned, shopifySigned, linearSigned] = yield* Effect.all([slack.sender.sign(body, Fixture.vectors.standard.id), shopify.sender.sign(body, Fixture.vectors.standard.id), linear.sender.sign(body, Fixture.vectors.standard.id)]);
            const sigService = yield* Signature.Signature;
            const generated = yield* sigService.generateKeyPair(Signature.ed25519);
            const discordPubHex = Hex.encode(yield* Signature.toBytes(generated.publicKey));
            const discordEndpoint = Fixture.makeEndpoint(Scheme.discord);
            const [discordSender, discordReceiver] = yield* Effect.all([Sender.make({ endpoint: discordEndpoint, secrets: [generated.privateKey], egress: Egress.permissive }), Receiver.make({ endpoint: discordEndpoint, secrets: [Redacted.make(discordPubHex)] })]);
            const discordSigned = yield* discordSender.sign(body, Fixture.vectors.standard.id);
            const results = yield* Effect.all([
                Fixture.verdict(slack.receiver, slackSigned),
                Fixture.verdict(shopify.receiver, shopifySigned),
                Fixture.verdict(linear.receiver, linearSigned),
                Fixture.verdict(discordReceiver, discordSigned),
                Fixture.verdict(discordReceiver, HttpClientRequest.bodyUint8Array(discordSigned, Fixture.encoder.encode('{"tampered":true}'), 'application/json')),
            ]);
            assert.deepStrictEqual(results, ['verified', 'verified', 'verified', 'verified', 'Mismatch']);
            assert.strictEqual(Option.getOrUndefined(Headers.get(slackSigned.headers, 'x-slack-signature'))?.startsWith('v0='), true);
            assert.strictEqual(Option.isSome(Headers.get(shopifySigned.headers, 'x-shopify-hmac-sha256')), true);
            assert.strictEqual(Option.isSome(Headers.get(linearSigned.headers, 'linear-signature')), true);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs and verifies bearer, cloudflare, cloudflareStream, doppler, gitlab, paddle, pulumi, and vercel schemes across Node and workerd',
        Effect.fnUntraced(function* () {
            const bytes = Fixture.encoder.encode(Fixture.vectors.standard.body);
            const body = Fixture.post(bytes);
            yield* Duration.seconds(Fixture.vectors.standard.at).pipe(Duration.toMillis, TestClock.setTime);
            const [bearer, cloudflare, cloudflareStream, doppler, gitlab, paddle, pulumi, vercel] = yield* Effect.all([
                Fixture.makePair(Scheme.bearer, 'bearer-secret-token'),
                Fixture.makePair(Scheme.cloudflare, 'cf-secret'),
                Fixture.makePair(Scheme.cloudflareStream, 'cf-stream-secret'),
                Fixture.makePair(Scheme.doppler, 'doppler-secret'),
                Fixture.makePair(Scheme.gitlab, 'gitlab-secret'),
                Fixture.makePair(Scheme.paddle, 'paddle-secret'),
                Fixture.makePair(Scheme.pulumi, 'pulumi-secret'),
                Fixture.makePair(Scheme.vercel, 'vercel-secret'),
            ]);
            const [bearerSigned, cfSigned, cfStreamSigned, dopplerSigned, gitlabSigned, paddleSigned, pulumiSigned, vercelSigned] = yield* Effect.all([
                bearer.sender.sign(body, Fixture.vectors.standard.id),
                cloudflare.sender.sign(body, Fixture.vectors.standard.id),
                cloudflareStream.sender.sign(body, Fixture.vectors.standard.id),
                doppler.sender.sign(body, Fixture.vectors.standard.id),
                gitlab.sender.sign(body, Fixture.vectors.standard.id),
                paddle.sender.sign(body, Fixture.vectors.standard.id),
                pulumi.sender.sign(body, Fixture.vectors.standard.id),
                vercel.sender.sign(body, Fixture.vectors.standard.id),
            ]);
            const results = yield* Effect.all([
                Fixture.verdict(bearer.receiver, bearerSigned),
                Fixture.verdict(bearer.receiver, HttpClientRequest.setHeader(body, 'authorization', 'bearer bearer-secret-token')),
                Fixture.verdict(bearer.receiver, HttpClientRequest.setHeader(body, 'authorization', 'Bearer ')),
                Fixture.verdict(bearer.receiver, Fixture.post(bytes, 'https://hooks.example.com/in?access_token=bearer-secret-token')),
                Fixture.verdict(bearer.receiver, Fixture.post(bytes, '/in?access_token=bearer-secret-token')),
                Fixture.verdict(bearer.receiver, Fixture.post(bytes, 'https://hooks.example.com/in?access_token=')),
                Fixture.verdict(bearer.receiver, HttpClientRequest.setHeader(body, 'authorization', 'Bearer wrong')),
                Fixture.verdict(cloudflare.receiver, cfSigned),
                Fixture.verdict(cloudflareStream.receiver, cfStreamSigned),
                Fixture.verdict(doppler.receiver, dopplerSigned),
                Fixture.verdict(gitlab.receiver, gitlabSigned),
                Fixture.verdict(paddle.receiver, paddleSigned),
                Fixture.verdict(paddle.receiver, HttpClientRequest.setHeader(paddleSigned, 'paddle-signature', Option.getOrElse(Headers.get(paddleSigned.headers, 'paddle-signature'), Function.constant('')).replace(';', '; '))),
                Fixture.verdict(pulumi.receiver, pulumiSigned),
                Fixture.verdict(vercel.receiver, vercelSigned),
                Fixture.verdict(paddle.receiver, HttpClientRequest.bodyUint8Array(paddleSigned, Fixture.encoder.encode('{"tampered":true}'), 'application/json')),
            ]);
            const sha1Key = yield* Mac.key(Mac.hmacSha1, Fixture.encoder.encode('wrong-algo-secret'));
            const wrongAlgo = yield* Effect.all([Effect.match(Scheme.standard.loadKey(sha1Key), { onSuccess: Function.constant('loaded'), onFailure: ({ _tag }) => _tag }), Effect.match(Scheme.stripe.loadKey(sha1Key), { onSuccess: Function.constant('loaded'), onFailure: ({ _tag }) => _tag })]);
            assert.deepStrictEqual(results, ['verified', 'verified', 'Mismatch', 'verified', 'verified', 'Unsigned', 'Mismatch', 'verified', 'verified', 'verified', 'verified', 'verified', 'verified', 'verified', 'verified', 'Mismatch']);
            assert.deepStrictEqual(wrongAlgo, ['CryptoError', 'CryptoError']);
            assert.strictEqual(Option.getOrUndefined(Headers.get(bearerSigned.headers, 'authorization')), 'Bearer bearer-secret-token');
            assert.strictEqual(Option.getOrUndefined(Headers.get(paddleSigned.headers, 'paddle-signature'))?.includes(';h1='), true);
            assert.strictEqual(Option.getOrUndefined(Headers.get(dopplerSigned.headers, 'x-doppler-signature'))?.startsWith('sha256='), true);
            assert.strictEqual(Option.getOrUndefined(Headers.get(cfStreamSigned.headers, 'webhook-signature'))?.includes(',sig1='), true);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs and verifies TwilioSignature for form-urlencoded and JSON bodySHA256 across Node and workerd',
        Effect.fnUntraced(function* () {
            const secret = Redacted.make('twilio-auth-token');
            const formUrl = 'https://hooks.example.com/twilio/sms';
            const form = (bytes: Uint8Array, contentType = 'application/x-www-form-urlencoded') => HttpClientRequest.post(formUrl).pipe(HttpClientRequest.bodyUint8Array(bytes, contentType));
            const formEndpoint = Endpoint.make({ protocol: TwilioSignature.sha1, payload: Schema.String, contentType: 'application/x-www-form-urlencoded' });
            const jsonEndpoint = Endpoint.make({ protocol: TwilioSignature.sha256, payload: Schema.Json });
            const [formSender, formReceiver, jsonSender, jsonReceiver, loadedSha1] = yield* Effect.all([
                Sender.make({ endpoint: formEndpoint, secrets: [secret], egress: Egress.permissive }),
                Receiver.make({ endpoint: formEndpoint, secrets: [secret] }),
                Sender.make({ endpoint: jsonEndpoint, secrets: [secret], egress: Egress.permissive }),
                Receiver.make({ endpoint: jsonEndpoint, secrets: [secret] }),
                TwilioSignature.sha1.loadKey(secret),
            ]);
            const twilio = (request: HttpClientRequest.HttpClientRequest) => Fixture.outcome(TwilioSignature.sha1.verify([loadedSha1], HttpServerRequest.fromClientRequest(request)));
            const [formSigned, repeatedSigned, getSigned] = yield* Effect.all([
                formSender.sign(form(Fixture.encoder.encode('To=%2B15558675310&From=%2B15017122661&Body=Hello+World'), 'application/x-www-form-urlencoded; charset=utf-8'), Fixture.vectors.standard.id),
                formSender.sign(form(Fixture.encoder.encode('b=2&a=3&a=1&a=3')), Fixture.vectors.standard.id),
                formSender.sign(HttpClientRequest.get(formUrl), Fixture.vectors.standard.id),
            ]);
            const formResults = yield* Effect.all([
                twilio(formSigned),
                repeatedSigned.pipe(HttpClientRequest.bodyUint8Array(Fixture.encoder.encode('a=1&a=3&b=2'), 'application/x-www-form-urlencoded'), twilio),
                formSigned.pipe(HttpClientRequest.bodyUint8Array(Fixture.invalidUtf8Json, 'application/x-www-form-urlencoded'), twilio),
                Fixture.verdict(formReceiver, HttpClientRequest.bodyUint8Array(formSigned, Fixture.encoder.encode('To=%2B1&Body=Tampered'), 'application/x-www-form-urlencoded')),
                twilio(getSigned),
            ]);
            const jsonBody = Fixture.encoder.encode(Fixture.vectors.standard.body);
            const jsonUrl = 'https://hooks.example.com/twilio/events?bodySHA256=ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
            const jsonSigned = yield* jsonSender.sign(Fixture.post(jsonBody, jsonUrl), Fixture.vectors.standard.id);
            const jsonResults = yield* Effect.all([
                Fixture.verdict(jsonReceiver, jsonSigned),
                Fixture.verdict(jsonReceiver, HttpClientRequest.bodyUint8Array(jsonSigned, Fixture.encoder.encode('{"other":1}'), 'application/json')),
                Fixture.verdict(jsonReceiver, HttpClientRequest.setUrl(jsonSigned, `${jsonUrl}&bodySHA256=ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198`)),
                Fixture.verdict(jsonReceiver, Fixture.post(jsonBody, jsonUrl)),
            ]);
            const sha256Key = yield* Mac.key(Mac.hmacSha256, Fixture.encoder.encode('twilio-auth-token'));
            const signRefusals = yield* Effect.all([
                Effect.match(TwilioSignature.sha1.loadKey(sha256Key), { onSuccess: Function.constant('loaded'), onFailure: ({ _tag }) => _tag }),
                Effect.match(jsonSender.sign(Fixture.post(jsonBody, 'https://hooks.example.com/twilio/events'), Fixture.vectors.standard.id), { onSuccess: Function.constant('signed'), onFailure: ({ _tag }) => _tag }),
                Effect.match(jsonSender.sign(Fixture.post(Fixture.encoder.encode('{"other":1}'), jsonUrl), Fixture.vectors.standard.id), { onSuccess: Function.constant('signed'), onFailure: ({ _tag }) => _tag }),
            ]);
            assert.deepStrictEqual(formResults, ['verified', 'verified', 'Mismatch', 'Mismatch', 'verified']);
            assert.deepStrictEqual(jsonResults, ['verified', 'Mismatch', 'Mismatch', 'Unsigned']);
            assert.deepStrictEqual(signRefusals, ['CryptoError', 'IllegalArgumentError', 'IllegalArgumentError']);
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
