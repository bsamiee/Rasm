import { assert, it } from '@effect/vitest';
import { Destination } from '@rasm/webhooks/destination';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { HttpSignature } from '@rasm/webhooks/signing/http-signature';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { TwilioSignature } from '@rasm/webhooks/signing/twilio';
import { Bytes, Cause, DateTime, Duration, Effect, Function, type Layer, Option, Record, Redacted, Schema } from 'effect';
import { type Digest, Mac, type SecureRandom, Signature } from 'effect/crypto';
import { Hex } from 'effect/encoding';
import { Headers } from 'effect/http';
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
            const [headers, forged] = yield* Effect.all([sender.sign(id, bytes), stranger.sign(id, bytes)]);
            const tampered = Record.map({ crowded: crowded(signed), cut: crowded(signed.replace(tail, '')), relabelled: signed.replace(label, 'v9') }, (text) => Headers.set(headers, scheme.signatureHeader, text));
            const outcomes = yield* Effect.all(Record.map({ signed: headers, ...tampered, forged, unsigned: Headers.remove(headers, scheme.signatureHeader) }, (changed) => Fixture.outcome(receiver.verify(changed, bytes))));
            const result = { header: Headers.get(headers, scheme.signatureHeader), body: yield* Fixture.outcome(receiver.verify(headers, bytes.subarray(1))), ...outcomes };
            assert.deepStrictEqual(result, { header: Option.some(signed), body: 'Mismatch', signed: accepted, crowded: accepted, cut: 'Mismatch', relabelled: 'Mismatch', forged: 'Mismatch', unsigned: 'Unsigned' });
        }, Effect.provide(crypto)),
    );

    it.effect.each([
        { label: 'no id header', change: Headers.remove('webhook-id'), expected: 'Unsigned' },
        { label: 'an empty id header', change: Headers.set('webhook-id', ''), expected: 'Unsigned' },
        { label: 'no timestamp header', change: Headers.remove('webhook-timestamp'), expected: 'Unsigned' },
        { label: 'an empty timestamp header', change: Headers.set('webhook-timestamp', ''), expected: 'Unsigned' },
        { label: 'an out-of-range safe integer timestamp', change: Headers.set('webhook-timestamp', '9007199254740991'), expected: 'Unsigned' },
        { label: 'a timestamp that is no number', change: Headers.set('webhook-timestamp', 'hello'), expected: 'Unsigned' },
        { label: 'a signature entry holding no value', change: Headers.set('webhook-signature', 'v1,'), expected: 'Mismatch' },
        { label: 'malformed signature entries before a valid one', change: Headers.set('webhook-signature', `v1 v1,not-base64! ${Fixture.vectors.standard.signed}`), expected: 'verified' },
    ])(
        'standard scheme: a request with $label verifies as $expected',
        Effect.fnUntraced(function* ({ change, expected }) {
            const { scheme, secret, id, at, bytes } = Fixture.vectors.standard;
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
            assert.strictEqual(yield* Fixture.outcome(receiver.verify(change(yield* sender.sign(id, bytes)), bytes)), expected);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'standard scheme: refuses empty secret, verifies unprefixed secret, and signs subarray bytes alone',
        Effect.fnUntraced(function* () {
            const { scheme, secret, id, at, bytes } = Fixture.vectors.binary;
            const [empty, { sender }] = yield* Effect.all([Effect.match(Fixture.makeReceiver(scheme, 'whsec_'), { onSuccess: Function.constant('built'), onFailure: ({ _tag }) => _tag }), Fixture.makePair(scheme, secret)]);
            yield* Duration.seconds(at).pipe(Duration.toMillis, TestClock.setTime);
            const margin = Fixture.encoder.encode('--');
            const headers = yield* sender.sign(id, Bytes.concat([margin, bytes, margin]).subarray(margin.length, margin.length + bytes.length));
            const unprefixed = yield* Effect.flatMap(Fixture.makeReceiver(scheme, secret.slice('whsec_'.length)), (reader) => Fixture.outcome(reader.verify(headers, bytes))).pipe(Effect.orElseSucceed(Function.constant('refused at construction')));
            assert.deepStrictEqual([empty, Headers.get(headers, scheme.signatureHeader), unprefixed], ['CryptoError', Option.some(Fixture.vectors.binary.signed), Fixture.vectors.binary.accepted]);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'standard scheme: signs a UTF-8 BOM like any other byte, decodes JSON after it, and refuses invalid UTF-8 bytes',
        Effect.fnUntraced(function* () {
            const { scheme, secret, id, bytes } = Fixture.vectors.standard;
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            const marked = Bytes.concat([Fixture.encoder.encode('\uFEFF'), bytes]);
            const [headers, invalidHeaders] = yield* Effect.all([sender.sign(id, marked), sender.sign(id, Fixture.invalidUtf8Json)]);
            const [event, unmarked, invalid] = yield* Effect.all([Effect.match(receiver.verify(headers, marked), { onSuccess: (delivery) => delivery.event, onFailure: ({ _tag }) => _tag }), Fixture.outcome(receiver.verify(headers, bytes)), Fixture.outcome(receiver.verify(invalidHeaders, Fixture.invalidUtf8Json))]);
            assert.deepStrictEqual([event, unmarked, invalid], [{ test: 2_432_232_314 }, 'Mismatch', 'SchemaError']);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs and verifies slack, shopify, linear, and discord schemes across WebCrypto and NodeCrypto',
        Effect.fnUntraced(function* () {
            const body = Fixture.encoder.encode(Fixture.vectors.standard.body);
            yield* Duration.seconds(Fixture.vectors.standard.at).pipe(Duration.toMillis, TestClock.setTime);
            const [slack, shopify, linear] = yield* Effect.all([Fixture.makePair(Scheme.slack, 'slack_signing_secret'), Fixture.makePair(Scheme.shopify, 'shopify_secret'), Fixture.makePair(Scheme.linear, 'linear_secret')]);
            const slackHeaders = yield* slack.sender.sign(Fixture.vectors.standard.id, body);
            const shopifyHeaders = yield* shopify.sender.sign(Fixture.vectors.standard.id, body);
            const linearHeaders = yield* linear.sender.sign(Fixture.vectors.standard.id, body);
            const sigService = yield* Signature.Signature;
            const generated = yield* sigService.generateKeyPair(Signature.ed25519);
            const discordPubHex = Hex.encode(yield* Signature.toBytes(generated.publicKey));
            const discordEndpoint = Fixture.makeEndpoint(Scheme.discord);
            const [discordSender, discordReceiver] = yield* Effect.all([Sender.make({ endpoint: discordEndpoint, secrets: [generated.privateKey], destination: Destination.permissive }), Receiver.make({ endpoint: discordEndpoint, secrets: [Redacted.make(discordPubHex)] })]);
            const discordHeaders = yield* discordSender.sign(Fixture.vectors.standard.id, body);
            const results = yield* Effect.all([
                Fixture.outcome(slack.receiver.verify(slackHeaders, body)),
                Fixture.outcome(shopify.receiver.verify(shopifyHeaders, body)),
                Fixture.outcome(linear.receiver.verify(linearHeaders, body)),
                Fixture.outcome(discordReceiver.verify(discordHeaders, body)),
                Fixture.outcome(discordReceiver.verify(discordHeaders, Fixture.encoder.encode('{"tampered":true}'))),
            ]);
            assert.deepStrictEqual(results, ['verified', 'verified', 'verified', 'verified', 'Mismatch']);
            assert.strictEqual(Option.getOrUndefined(Headers.get(slackHeaders, 'x-slack-signature'))?.startsWith('v0='), true);
            assert.strictEqual(Option.isSome(Headers.get(shopifyHeaders, 'x-shopify-hmac-sha256')), true);
            assert.strictEqual(Option.isSome(Headers.get(linearHeaders, 'linear-signature')), true);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs and verifies bearer, cloudflare, cloudflareStream, doppler, gitlab, paddle, pulumi, and vercel schemes across Node and workerd',
        Effect.fnUntraced(function* () {
            const body = Fixture.encoder.encode(Fixture.vectors.standard.body);
            const url = 'https://hooks.example.com/in?access_token=bearer-secret-token';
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
            const [bearerHeaders, cfHeaders, cfStreamHeaders, dopplerHeaders, gitlabHeaders, paddleHeaders, pulumiHeaders, vercelHeaders] = yield* Effect.all([
                bearer.sender.sign(Fixture.vectors.standard.id, body),
                cloudflare.sender.sign(Fixture.vectors.standard.id, body),
                cloudflareStream.sender.sign(Fixture.vectors.standard.id, body),
                doppler.sender.sign(Fixture.vectors.standard.id, body),
                gitlab.sender.sign(Fixture.vectors.standard.id, body),
                paddle.sender.sign(Fixture.vectors.standard.id, body),
                pulumi.sender.sign(Fixture.vectors.standard.id, body),
                vercel.sender.sign(Fixture.vectors.standard.id, body),
            ]);
            const results = yield* Effect.all([
                Fixture.outcome(bearer.receiver.verify(bearerHeaders, body)),
                Fixture.outcome(bearer.receiver.verify(Headers.fromInput({ authorization: 'bearer bearer-secret-token' }), body)),
                Fixture.outcome(bearer.receiver.verify(Headers.fromInput({ authorization: 'Bearer ' }), body)),
                Fixture.outcome(bearer.receiver.verify(Headers.empty, body, { url })),
                Fixture.outcome(bearer.receiver.verify(Headers.empty, body, { url: '/in?access_token=bearer-secret-token' })),
                Fixture.outcome(bearer.receiver.verify(Headers.empty, body, { url: 'https://hooks.example.com/in?access_token=' })),
                Fixture.outcome(bearer.receiver.verify(Headers.fromInput({ authorization: 'Bearer wrong' }), body)),
                Fixture.outcome(cloudflare.receiver.verify(cfHeaders, body)),
                Fixture.outcome(cloudflareStream.receiver.verify(cfStreamHeaders, body)),
                Fixture.outcome(doppler.receiver.verify(dopplerHeaders, body)),
                Fixture.outcome(gitlab.receiver.verify(gitlabHeaders, body)),
                Fixture.outcome(paddle.receiver.verify(paddleHeaders, body)),
                Fixture.outcome(paddle.receiver.verify(Headers.set(paddleHeaders, 'paddle-signature', Option.getOrElse(Headers.get(paddleHeaders, 'paddle-signature'), Function.constant('')).replace(';', '; ')), body)),
                Fixture.outcome(pulumi.receiver.verify(pulumiHeaders, body)),
                Fixture.outcome(vercel.receiver.verify(vercelHeaders, body)),
                Fixture.outcome(paddle.receiver.verify(paddleHeaders, Fixture.encoder.encode('{"tampered":true}'))),
            ]);
            const sha1Key = yield* Mac.key(Mac.hmacSha1, Fixture.encoder.encode('wrong-algo-secret'));
            const wrongAlgo = yield* Effect.all([Effect.match(Scheme.standard.loadKey(sha1Key), { onSuccess: Function.constant('loaded'), onFailure: ({ _tag }) => _tag }), Effect.match(Scheme.stripe.loadKey(sha1Key), { onSuccess: Function.constant('loaded'), onFailure: ({ _tag }) => _tag })]);
            assert.deepStrictEqual(results, ['verified', 'verified', 'Mismatch', 'verified', 'verified', 'Unsigned', 'Mismatch', 'verified', 'verified', 'verified', 'verified', 'verified', 'verified', 'verified', 'verified', 'Mismatch']);
            assert.deepStrictEqual(wrongAlgo, ['CryptoError', 'CryptoError']);
            assert.strictEqual(Option.getOrUndefined(Headers.get(bearerHeaders, 'authorization')), 'Bearer bearer-secret-token');
            assert.strictEqual(Option.getOrUndefined(Headers.get(paddleHeaders, 'paddle-signature'))?.includes(';h1='), true);
            assert.strictEqual(Option.getOrUndefined(Headers.get(dopplerHeaders, 'x-doppler-signature'))?.startsWith('sha256='), true);
            assert.strictEqual(Option.getOrUndefined(Headers.get(cfStreamHeaders, 'webhook-signature'))?.includes(',sig1='), true);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs and verifies TwilioSignature for form-urlencoded and JSON bodySHA256 across Node and workerd',
        Effect.fnUntraced(function* () {
            const secret = Redacted.make('twilio-auth-token');
            const formUrl = 'https://hooks.example.com/twilio/sms';
            const formBody = Fixture.encoder.encode('To=%2B15558675310&From=%2B15017122661&Body=Hello+World');
            const formEndpoint = Endpoint.make({ protocol: TwilioSignature.sha1, payload: Schema.String, contentType: 'application/x-www-form-urlencoded' });
            const jsonEndpoint = Endpoint.make({ protocol: TwilioSignature.sha256, payload: Schema.Json });
            const [formSender, formReceiver, jsonSender, jsonReceiver] = yield* Effect.all([
                Sender.make({ endpoint: formEndpoint, secrets: [secret], destination: Destination.permissive }),
                Receiver.make({ endpoint: formEndpoint, secrets: [secret] }),
                Sender.make({ endpoint: jsonEndpoint, secrets: [secret], destination: Destination.permissive }),
                Receiver.make({ endpoint: jsonEndpoint, secrets: [secret] }),
            ]);
            const formHeaders = yield* formSender.sign(Fixture.vectors.standard.id, formBody, { method: 'POST', url: formUrl, headers: Headers.fromInput({ 'content-type': 'application/x-www-form-urlencoded; charset=utf-8' }) });
            const loadedSha1 = yield* TwilioSignature.sha1.loadKey(secret);
            const now = yield* DateTime.now;
            const formVerified = yield* TwilioSignature.sha1.verifyMessage([loadedSha1], {
                method: 'POST',
                url: formUrl,
                headers: Headers.set(formHeaders, 'content-type', 'application/x-www-form-urlencoded; charset=utf-8'),
                body: formBody,
                now,
                tolerance: Fixture.tolerance,
            });
            const repeatedForm = Fixture.encoder.encode('b=2&a=3&a=1&a=3');
            const canonicalForm = Fixture.encoder.encode('a=1&a=3&b=2');
            const repeatedHeaders = yield* formSender.sign(Fixture.vectors.standard.id, repeatedForm, { method: 'POST', url: formUrl, headers: Headers.fromInput({ 'content-type': 'application/x-www-form-urlencoded' }) });
            const [repeatedMatch, badFormUtf8] = yield* Effect.all([
                Fixture.outcome(TwilioSignature.sha1.verifyMessage([loadedSha1], { method: 'POST', url: formUrl, headers: Headers.set(repeatedHeaders, 'content-type', 'application/x-www-form-urlencoded'), body: canonicalForm, now, tolerance: Fixture.tolerance })),
                Fixture.outcome(TwilioSignature.sha1.verifyMessage([loadedSha1], { method: 'POST', url: formUrl, headers: Headers.set(formHeaders, 'content-type', 'application/x-www-form-urlencoded'), body: Fixture.invalidUtf8Json, now, tolerance: Fixture.tolerance })),
            ]);
            const formTampered = yield* Fixture.outcome(formReceiver.verify(Headers.set(formHeaders, 'content-type', 'application/x-www-form-urlencoded'), Fixture.encoder.encode('To=%2B1&Body=Tampered'), { method: 'POST', url: formUrl }));
            const getHeaders = yield* formSender.sign(Fixture.vectors.standard.id, new Uint8Array(), { method: 'GET', url: formUrl, headers: Headers.empty });
            const getVerified = yield* Fixture.outcome(TwilioSignature.sha1.verifyMessage([loadedSha1], { method: 'GET', url: formUrl, headers: getHeaders, body: new Uint8Array(), now, tolerance: Fixture.tolerance }));
            const jsonBody = Fixture.encoder.encode(Fixture.vectors.standard.body);
            const digestHex = 'ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
            const jsonUrl = `https://hooks.example.com/twilio/events?bodySHA256=${digestHex}`;
            const relativeJsonUrl = `/twilio/events?bodySHA256=${digestHex}`;
            const duplicateDigestUrl = `${jsonUrl}&bodySHA256=${digestHex}`;
            const [jsonHeaders, relativeHeaders] = yield* Effect.all([
                jsonSender.sign(Fixture.vectors.standard.id, jsonBody, { method: 'POST', url: jsonUrl, headers: Headers.fromInput({ 'content-type': 'application/json' }) }),
                jsonSender.sign(Fixture.vectors.standard.id, jsonBody, { method: 'POST', url: relativeJsonUrl, headers: Headers.fromInput({ 'content-type': 'application/json' }) }),
            ]);
            const jsonResults = yield* Effect.all([
                Fixture.outcome(jsonReceiver.verify(Headers.set(jsonHeaders, 'content-type', 'application/json'), jsonBody, { method: 'POST', url: jsonUrl })),
                Fixture.outcome(jsonReceiver.verify(Headers.set(relativeHeaders, 'content-type', 'application/json'), jsonBody, { method: 'POST', url: relativeJsonUrl })),
                Fixture.outcome(jsonReceiver.verify(Headers.set(jsonHeaders, 'content-type', 'application/json'), Fixture.encoder.encode('{"other":1}'), { method: 'POST', url: jsonUrl })),
                Fixture.outcome(jsonReceiver.verify(Headers.set(jsonHeaders, 'content-type', 'application/json'), jsonBody, { method: 'POST', url: duplicateDigestUrl })),
                Fixture.outcome(jsonReceiver.verify(Headers.empty, jsonBody, { method: 'POST', url: jsonUrl })),
            ]);
            const sha256Key = yield* Mac.key(Mac.hmacSha256, Fixture.encoder.encode('twilio-auth-token'));
            const signRefusals = yield* Effect.all([
                Effect.match(TwilioSignature.sha1.loadKey(sha256Key), { onSuccess: Function.constant('loaded'), onFailure: ({ _tag }) => _tag }),
                Effect.match(jsonSender.sign(Fixture.vectors.standard.id, jsonBody, { method: 'POST', url: 'https://hooks.example.com/twilio/events', headers: Headers.fromInput({ 'content-type': 'application/json' }) }), { onSuccess: Function.constant('signed'), onFailure: ({ _tag }) => _tag }),
                Effect.match(jsonSender.sign(Fixture.vectors.standard.id, Fixture.encoder.encode('{"other":1}'), { method: 'POST', url: jsonUrl, headers: Headers.fromInput({ 'content-type': 'application/json' }) }), { onSuccess: Function.constant('signed'), onFailure: ({ _tag }) => _tag }),
            ]);
            assert.strictEqual(Option.isNone(formVerified.id), true);
            assert.deepStrictEqual([repeatedMatch, badFormUtf8, formTampered, getVerified], ['verified', 'Mismatch', 'Mismatch', 'verified']);
            assert.deepStrictEqual(jsonResults, ['verified', 'verified', 'Mismatch', 'Mismatch', 'Unsigned']);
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
            const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [privateKey], destination: Destination.permissive }), Receiver.make({ endpoint, secrets: [Redacted.make(publicKey)] })]);
            const ours = yield* sender.sign(Fixture.vectors.standard.id, body);
            const refVerifier = new standardwebhooks.WebhookAsymmetric(endpointId, [publicKey]);
            const refSigner = new standardwebhooks.WebhookAsymmetricSigner(Redacted.value(privateKey));
            const refVerified = refVerifier.verify(Fixture.vectors.standard.body, { ...ours });
            const refSig = refSigner.sign(endpointId, Fixture.vectors.standard.id, DateTime.toDate(now), Fixture.vectors.standard.body);
            const fromRef = yield* receiver.verify(
                Headers.fromInput({
                    'webhook-id': Fixture.vectors.standard.id,
                    'webhook-timestamp': `${DateTime.toEpochSeconds(now)}`,
                    'webhook-signature': refSig,
                }),
                body,
            );
            const challenge = 'challenge-token-2026';
            const symRef = new standardwebhooks.Webhook(Redacted.value(generatedSecret));
            const v1Ours = yield* Scheme.standard.signChallenge(generatedSecret, challenge);
            const v2aOurs = yield* scheme.signChallenge(Redacted.make(publicKey), challenge);
            symRef.verifyEndpointVerificationResponse(challenge, v1Ours);
            refVerifier.verifyEndpointVerificationResponse(challenge, v2aOurs);
            yield* Scheme.standard.verifyChallenge([generatedSecret], challenge, symRef.endpointVerificationResponse(challenge));
            yield* scheme.verifyChallenge([Redacted.make(publicKey)], challenge, refVerifier.endpointVerificationResponse(challenge));
            assert.deepStrictEqual([refVerified, fromRef.event], [{ test: 2_432_232_314 }, { test: 2_432_232_314 }]);
        }, Effect.provide(crypto)),
    );

    it.effect(
        'signs and verifies RFC 9421 HttpSignature across ed25519, ecdsa-p256, rsa-v1_5-sha256, and hmac-sha256 with Content-Digest and staleness checks on Node and workerd',
        Effect.fnUntraced(function* () {
            const url = 'https://hooks.example.com/rfc9421';
            const body = Fixture.encoder.encode(Fixture.vectors.standard.body);
            yield* Duration.seconds(Fixture.vectors.standard.at).pipe(Duration.toMillis, TestClock.setTime);
            const sigService = yield* Signature.Signature;
            const [edPair, ecPair, rsaPair] = yield* Effect.all([sigService.generateKeyPair(Signature.ed25519), sigService.generateKeyPair(Signature.ecdsaP256), sigService.generateKeyPair(Signature.rsaPkcs1v15Sha256)]);
            const edEndpoint = Fixture.makeEndpoint(HttpSignature.ed25519);
            const ecEndpoint = Fixture.makeEndpoint(HttpSignature.ecdsaP256);
            const rsaEndpoint = Fixture.makeEndpoint(HttpSignature.rsaPkcs1v15Sha256);
            const hmacEndpoint = Fixture.makeEndpoint(HttpSignature.hmacSha256);
            const [edSender, edReceiver, ecSender, ecReceiver, rsaSender, rsaReceiver, hmacSender, hmacReceiver] = yield* Effect.all([
                Sender.make({ endpoint: edEndpoint, secrets: [{ keyid: 'ed-1', key: edPair.privateKey }], destination: Destination.permissive }),
                Receiver.make({ endpoint: edEndpoint, secrets: [{ keyid: 'ed-1', key: edPair.publicKey }] }),
                Sender.make({ endpoint: ecEndpoint, secrets: [{ keyid: 'ec-1', key: ecPair.privateKey }], destination: Destination.permissive }),
                Receiver.make({ endpoint: ecEndpoint, secrets: [{ keyid: 'ec-1', key: ecPair.publicKey }] }),
                Sender.make({ endpoint: rsaEndpoint, secrets: [{ keyid: 'rsa-1', key: rsaPair.privateKey }], destination: Destination.permissive }),
                Receiver.make({ endpoint: rsaEndpoint, secrets: [{ keyid: 'rsa-1', key: rsaPair.publicKey }] }),
                Sender.make({ endpoint: hmacEndpoint, secrets: [{ keyid: 'hm-1', key: Redacted.make('rfc9421-shared-secret') }], destination: Destination.permissive }),
                Receiver.make({ endpoint: hmacEndpoint, secrets: [{ keyid: 'hm-1', key: Redacted.make('rfc9421-shared-secret') }] }),
            ]);
            const [edHeaders, ecHeaders, rsaHeaders, hmacHeaders] = yield* Effect.all([
                edSender.sign(Fixture.vectors.standard.id, body, { method: 'POST', url }),
                ecSender.sign(Fixture.vectors.standard.id, body, { method: 'POST', url }),
                rsaSender.sign(Fixture.vectors.standard.id, body, { method: 'POST', url }),
                hmacSender.sign(Fixture.vectors.standard.id, body, { method: 'POST', url }),
            ]);
            const results = yield* Effect.all([
                Fixture.outcome(edReceiver.verify(edHeaders, body, { method: 'POST', url })),
                Fixture.outcome(ecReceiver.verify(ecHeaders, body, { method: 'POST', url })),
                Fixture.outcome(rsaReceiver.verify(rsaHeaders, body, { method: 'POST', url })),
                Fixture.outcome(hmacReceiver.verify(hmacHeaders, body, { method: 'POST', url })),
                Fixture.outcome(edReceiver.verify(edHeaders, Fixture.encoder.encode('{"tampered":true}'), { method: 'POST', url })),
                Fixture.outcome(edReceiver.verify(edHeaders, body, { method: 'POST', url: 'https://other.example.com/rfc9421' })),
                Fixture.outcome(edReceiver.verify(Headers.remove(edHeaders, 'signature'), body, { method: 'POST', url })),
            ]);
            yield* TestClock.adjust('6 minutes');
            const stale = yield* Fixture.outcome(edReceiver.verify(edHeaders, body, { method: 'POST', url }));
            assert.deepStrictEqual([...results, stale], ['verified', 'verified', 'verified', 'verified', 'Mismatch', 'Mismatch', 'Unsigned', 'Stale']);
            assert.strictEqual(Option.isSome(Headers.get(edHeaders, 'content-digest')), true);
            assert.strictEqual(Option.isSome(Headers.get(edHeaders, 'signature-input')), true);
        }, Effect.provide(crypto)),
    );

    it.live.each(Record.keys(references))(
        'exchanges signatures with the %s reference library',
        Effect.fnUntraced(function* (name) {
            const { scheme, secret, exchange } = references[name];
            const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
            const now = yield* DateTime.now;
            const bytes = Fixture.encoder.encode(Fixture.vectors.standard.body);
            const { accepted, theirs } = yield* exchange(yield* sender.sign(Fixture.vectors.standard.id, bytes), now);
            const { event } = yield* receiver.verify(Headers.fromInput(theirs), bytes);
            assert.deepStrictEqual([accepted, event], [true, { test: 2_432_232_314 }]);
        }, Effect.provide(crypto)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { signatures };
