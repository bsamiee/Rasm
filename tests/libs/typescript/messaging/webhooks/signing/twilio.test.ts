import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpError } from '@rasm/http/errors';
import { TwilioSignature } from '@rasm/webhooks/signing/twilio';
import { Effect, Redacted } from 'effect';
import { Mac } from 'effect/crypto';
import { Headers, HttpBody, HttpClientRequest, HttpServerRequest, Url, UrlParams } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const providerBody = '{"fixture": "café", "count": 17}\n';
const invalidUtf8 = Uint8Array.from([0x7b, 0x22, 0x61, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d]);
const twilioDocs = 'https://www.twilio.com/docs/usage/security';
const twilioJsonUrl = new URL('https://hooks.example.com/twilio/events?bodySHA256=a751a3b4031e2f8c35bd42267bb583f88a44cbcc7ffbf1083c78514fb94fdb78');
const twilioUrl = new URL('/twilio/sms', twilioJsonUrl);
const twilioSecret = 'twilio-fixture-secret';

const form = (target: string | URL, body: string, contentType = HttpBody.urlParams(UrlParams.empty).contentType) => HttpClientRequest.post(target).pipe(HttpClientRequest.bodyText(body, contentType));
const jsonPost = (target: string | URL, body: string) => HttpClientRequest.post(target).pipe(HttpClientRequest.bodyText(body, 'application/json'));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'Twilio SHA1 refuses a key of the wrong HMAC algorithm',
    Effect.fnUntraced(function* () {
        const key = yield* Mac.key(Mac.hmacSha256, encoder.encode('wrong-algorithm'));
        const failure = yield* Effect.flip(TwilioSignature.sha1.loadVerifier([key]));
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
    { vector: 'independent Python hmac form with sorted unique repeated values', source: 'https://github.com/twilio/twilio-node/blob/main/src/webhooks/webhooks.ts', secret: twilioSecret, url: twilioUrl, body: 'b=2&a=3&a=1&a=3', canonical: 'a=1&a=3&b=2', signature: 'HD9XlNXNHotGT3tLiDo9Ra7+tK8=' },
    { vector: 'independent Python hmac form with question mark in first field name', source: 'https://url.spec.whatwg.org/#concept-urlencoded-parser', secret: twilioSecret, url: Url.setUrlParams(twilioUrl, { a: '1' }), body: '?alpha=13&z=2', canonical: '%3Falpha=13&z=2', signature: 'Tx/NDTnhmxoxuIuxe3Ha9FClAyY=' },
])(
    'Twilio matches the $vector vector ($source) and verifies rotated keys',
    Effect.fnUntraced(function* ({ secret, url, body, canonical, signature }) {
        const key = Redacted.make(secret);
        const [{ sign }, { verify }] = yield* Effect.all([TwilioSignature.sha1.loadSigner([key]), TwilioSignature.sha1.loadVerifier([Redacted.make('rotated-secret'), key])]);
        const signed = yield* sign(form(url, body, 'application/x-www-form-urlencoded; charset=utf-8'));
        const reference = HttpClientRequest.setHeader(form(url, canonical), 'x-twilio-signature', signature);
        assertSome(Headers.get(signed.headers, 'x-twilio-signature'), signature);
        yield* verify(HttpServerRequest.fromClientRequest(reference));
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'changed form body', request: HttpClientRequest.setHeader(form(twilioUrl, 'a=1&a=4&b=2'), 'x-twilio-signature', 'HD9XlNXNHotGT3tLiDo9Ra7+tK8='), reason: 'Mismatch', subject: 'x-twilio-signature' },
    { label: 'invalid UTF-8 form body', request: HttpClientRequest.post(twilioUrl).pipe(HttpClientRequest.bodyUint8Array(invalidUtf8, HttpBody.urlParams(UrlParams.empty).contentType), HttpClientRequest.setHeader('x-twilio-signature', 'HD9XlNXNHotGT3tLiDo9Ra7+tK8=')), reason: 'Mismatch', subject: 'body' },
    { label: 'malformed base64 signature', request: HttpClientRequest.setHeader(form(twilioUrl, 'a=1'), 'x-twilio-signature', '!!!'), reason: 'Mismatch', subject: 'x-twilio-signature' },
    { label: 'empty bodySHA256 query parameter', request: HttpClientRequest.setHeader(jsonPost(Url.setUrlParams(twilioUrl, { bodySHA256: '' }), providerBody), 'x-twilio-signature', 'zwuhMYqAZk4xAAD3XtrpNUDOE6M='), reason: 'Unsigned', subject: 'bodySHA256' },
    { label: 'non-hex bodySHA256 query parameter', request: HttpClientRequest.setHeader(jsonPost(Url.setUrlParams(twilioUrl, { bodySHA256: 'zzzz' }), providerBody), 'x-twilio-signature', 'zwuhMYqAZk4xAAD3XtrpNUDOE6M='), reason: 'Mismatch', subject: 'bodySHA256' },
])(
    'Twilio refuses $label as $reason on $subject',
    Effect.fnUntraced(function* ({ request, reason, subject }) {
        const { verify } = yield* TwilioSignature.sha1.loadVerifier([Redacted.make(twilioSecret)]);
        const failure = yield* Effect.flip(verify(HttpServerRequest.fromClientRequest(request)));
        assertInstanceOf(failure, HttpError);
        assert.deepStrictEqual([failure.reason._tag, failure.subject], [reason, subject]);
    }, Effect.provide(layer)),
);

it.effect(
    'Twilio excludes the URL fragment when signing a GET (independent Python hmac URL-only vector)',
    Effect.fnUntraced(function* () {
        const key = Redacted.make(twilioSecret);
        const [{ sign }, { verify }] = yield* Effect.all([TwilioSignature.sha1.loadSigner([key]), TwilioSignature.sha1.loadVerifier([key])]);
        const request = HttpClientRequest.get(twilioUrl, { urlParams: { foo: '1' } });
        const signature = 'j6HjpnDXSY8aXEnYAqcCca8lMK4=';
        assertSome(Headers.get((yield* sign(HttpClientRequest.setHash(request, 'local-fragment'))).headers, 'x-twilio-signature'), signature);
        yield* request.pipe(HttpClientRequest.setHeader('x-twilio-signature', signature), HttpServerRequest.fromClientRequest, verify);
    }, Effect.provide(layer)),
);

it.effect.each([
    { protocol: TwilioSignature.sha1, name: 'documented HMAC-SHA1', signature: 'zwuhMYqAZk4xAAD3XtrpNUDOE6M=' },
    { protocol: TwilioSignature.sha256, name: 'library HMAC-SHA256 variant', signature: 'TQUjxrRFiTb8eeMIIoINyWunuJwyY9HCS/Dl/kiFVQE=' },
])(
    `Twilio JSON $name matches an independent Python hmac and hashlib bodySHA256 vector (${twilioDocs})`,
    Effect.fnUntraced(function* ({ protocol, signature }) {
        const key = Redacted.make(twilioSecret);
        const [{ sign }, { verify }] = yield* Effect.all([protocol.loadSigner([key]), protocol.loadVerifier([key])]);
        const request = jsonPost(twilioJsonUrl, providerBody);
        const reference = HttpClientRequest.setHeader(request, 'x-twilio-signature', signature);
        assertSome(Headers.get((yield* sign(request)).headers, 'x-twilio-signature'), signature);
        yield* verify(HttpServerRequest.fromClientRequest(reference));
        const changed = yield* reference.pipe(HttpClientRequest.bodyUint8Array(encoder.encode('{"other":1}'), 'application/json'), HttpServerRequest.fromClientRequest, verify, Effect.flip);
        assertInstanceOf(changed, HttpError);
        assert.deepStrictEqual([changed.reason._tag, changed.subject], ['Mismatch', 'bodySHA256']);
        const unsigned = yield* Effect.flip(verify(HttpServerRequest.fromClientRequest(request)));
        assertInstanceOf(unsigned, HttpError);
        assert.deepStrictEqual([unsigned.reason._tag, unsigned.subject], ['Unsigned', 'x-twilio-signature']);
    }, Effect.provide(layer)),
);

it.effect.each([
    { name: 'relative URL', request: form(twilioUrl.pathname, 'a=1') },
    { name: 'missing SHA256 body digest', request: jsonPost(Url.setSearch(twilioJsonUrl, ''), providerBody) },
    { name: 'body does not match URL digest', request: jsonPost(twilioJsonUrl, '{"other":1}') },
    {
        name: 'ambiguous repeated body digest',
        request: jsonPost(
            Url.modifyUrlParams(twilioJsonUrl, (params) => UrlParams.appendAll(params, params)),
            providerBody,
        ),
    },
])(
    'Twilio refuses to sign with $name',
    Effect.fnUntraced(function* ({ request }) {
        const { sign } = yield* TwilioSignature.sha1.loadSigner([Redacted.make(twilioSecret)]);
        assert.strictEqual((yield* Effect.flip(sign(request)))._tag, 'IllegalArgumentError');
    }, Effect.provide(layer)),
);
