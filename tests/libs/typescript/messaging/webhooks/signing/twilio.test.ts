import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { TwilioSignature } from '@rasm/webhooks/signing/twilio';
import { Effect, Option, Redacted } from 'effect';
import { Mac } from 'effect/crypto';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { Fixture } from '#/signed-request';

// --- [CONSTANTS] -----------------------------------------------------------------------

const providerBody = '{"fixture": "café", "count": 17}\n';
const twilioDocs = 'https://www.twilio.com/docs/usage/security';
const twilioUrl = 'https://hooks.example.com/twilio/sms';
const twilioJsonUrl = 'https://hooks.example.com/twilio/events?bodySHA256=a751a3b4031e2f8c35bd42267bb583f88a44cbcc7ffbf1083c78514fb94fdb78';
const twilioSecret = 'twilio-fixture-secret';

// --- [OPERATIONS] ----------------------------------------------------------------------

const form = (url: string, body: string, contentType = 'application/x-www-form-urlencoded') => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(Fixture.encoder.encode(body), contentType));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'Twilio SHA1 refuses a key of the wrong HMAC algorithm',
    Effect.fnUntraced(function* () {
        const key = yield* Mac.key(Mac.hmacSha256, Fixture.encoder.encode('fixture-wrong-algorithm'));
        const failure = yield* Effect.flip(TwilioSignature.sha1.loadKey(key));
        assert.strictEqual(failure._tag, 'CryptoError');
    }, Effect.provide(layer)),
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
    { vector: 'constructed Python hmac form with sorted unique repeated values', source: 'https://github.com/twilio/twilio-node/blob/main/src/webhooks/webhooks.ts', secret: twilioSecret, url: twilioUrl, body: 'b=2&a=3&a=1&a=3', canonical: 'a=1&a=3&b=2', signature: 'HD9XlNXNHotGT3tLiDo9Ra7+tK8=' },
    { vector: 'constructed Python hmac form with question mark in first field name', source: 'https://url.spec.whatwg.org/#concept-urlencoded-parser', secret: twilioSecret, url: `${twilioUrl}?a=1`, body: '?alpha=13&z=2', canonical: '%3Falpha=13&z=2', signature: 'Tx/NDTnhmxoxuIuxe3Ha9FClAyY=' },
])(
    'Twilio matches the $vector vector ($source)',
    Effect.fnUntraced(function* ({ secret, url, body, canonical, signature }) {
        const protocol = TwilioSignature.sha1;
        const key = yield* protocol.loadKey(Redacted.make(secret));
        const signed = yield* protocol.sign([key], form(url, body, 'application/x-www-form-urlencoded; charset=utf-8'));
        const reference = HttpClientRequest.setHeader(form(url, canonical), 'x-twilio-signature', signature);
        assert.deepStrictEqual(Headers.get(signed.headers, 'x-twilio-signature'), Option.some(signature));
        assert.strictEqual(yield* Fixture.outcome(protocol.verify([key], HttpServerRequest.fromClientRequest(reference))), 'verified');
    }, Effect.provide(layer)),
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
    }, Effect.provide(layer)),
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
    }, Effect.provide(layer)),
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
    }, Effect.provide(layer)),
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
    }, Effect.provide(layer)),
);
