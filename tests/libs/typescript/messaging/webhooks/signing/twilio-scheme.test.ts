import { createHmac } from 'node:crypto';
import { ClientRequest } from 'node:http';
import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpError } from '@rasm/http/errors';
import { Twilio } from '@rasm/webhooks/providers/twilio';
import { TwilioScheme } from '@rasm/webhooks/signing/twilio-scheme';
import { Effect, Redacted } from 'effect';
import { Headers, HttpBody, HttpClientRequest, HttpServerRequest, Url, UrlParams } from 'effect/http';
import { outcome } from '#/outcome';
import { serve } from '#/serve';

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const providerBody = '{"fixture": "café", "count": 17}\n';
const invalidUtf8 = Uint8Array.from([0x7b, 0x22, 0x61, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d]);
const twilioDocs = 'https://www.twilio.com/docs/usage/security';
const twilioJsonUrl = new URL('https://hooks.example.com/twilio/events?bodySHA256=a751a3b4031e2f8c35bd42267bb583f88a44cbcc7ffbf1083c78514fb94fdb78');
const twilioUrl = new URL('/twilio/sms', twilioJsonUrl);
const emptyNonce = { nonce: '' };
const twilioSecret = 'twilio-fixture-secret';

const form = (target: string | URL, body: string, contentType = HttpBody.urlParams(UrlParams.empty).contentType) => HttpClientRequest.post(target).pipe(HttpClientRequest.bodyText(body, contentType));
const jsonPost = (target: string | URL, body: string) => HttpClientRequest.post(target).pipe(HttpClientRequest.bodyText(body, 'application/json'));

// --- [TESTS] ---------------------------------------------------------------------------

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
        const [{ sign }, { verify }] = yield* Effect.all([TwilioScheme.loadSigner([key]), TwilioScheme.loadVerifier([Redacted.make('rotated-secret'), key])]);
        const signedRequest = yield* sign(form(url, body, 'application/x-www-form-urlencoded; charset=utf-8'), emptyNonce);
        const reference = HttpClientRequest.setHeader(form(url, canonical), 'x-twilio-signature', signature);
        assertSome(Headers.get(signedRequest.headers, 'x-twilio-signature'), signature);
        yield* verify(HttpServerRequest.fromClientRequest(reference));
    }, Effect.provide(layer)),
);

it.effect.each([
    { signedVariant: 'no port', url: 'https://mycompany.com:1234/myapp.php?foo=1&bar=2', signature: 'RSOYDt4T1cUTdK1PDd93/VVr8B8=' },
    { signedVariant: 'port 443', url: 'https://mycompany.com/myapp.php?foo=1&bar=2', signature: 'kvajT1Ptam85bY51eRf/AJRuM3w=' },
    { signedVariant: 'port 80', url: 'http://mycompany.com/myapp.php?foo=1&bar=2', signature: '0ZXoZLH/DfblKGATFgpif+LLRf4=' },
    { signedVariant: 'port 1234', url: 'http://mycompany.com:1234/myapp.php?foo=1&bar=2', signature: 'Zmvh+3yNM1Phv2jhDCwEM3q5ebU=' },
    { signedVariant: 'an unescaped quote', url: "https://mycompany.com/myapp.php?foo=1&bar=2&Body=It's+amazing", signature: 'TfZzewPq8wqrGlMfyAud8+/IvJ0=' },
])(
    `Twilio accepts a request for $url signed over $signedVariant (https://github.com/twilio/twilio-node/blob/main/spec/validation.spec.js), and refuses it for another host or query`,
    Effect.fnUntraced(function* ({ url, signature }) {
        const { verify } = yield* TwilioScheme.loadVerifier([Redacted.make('12345')]);
        const answers = yield* Effect.forEach([url, url.replace('mycompany.com', 'mycompany.org'), url.replace('foo=1', 'foo=2')], (target) =>
            outcome(verify(HttpServerRequest.fromClientRequest(HttpClientRequest.setHeader(form(target, 'CallSid=CA1234567890ABCDE&Caller=%2B14158675309&Digits=1234&From=%2B14158675309&To=%2B18005551212'), 'x-twilio-signature', signature)))),
        );
        assert.deepStrictEqual(answers, ['accepted', 'Mismatch', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect.each([
    { signedTarget: "/in?escaped=%27&plain='", requestTarget: "/in?escaped=%27&plain='", status: 204 },
    { signedTarget: "/in?Body=It's+amazing", requestTarget: '/in?Body=It%27s+amazing', status: 204 },
    { signedTarget: "/in?name=James%20O'hara", requestTarget: '/in?name=James+O%27hara', status: 204 },
    { signedTarget: "/in?name=James+O'hara", requestTarget: "/in?name=James+O'hare", status: 401 },
])(
    'answers $status to a request for $requestTarget that Twilio signed as $signedTarget (https://github.com/twilio/twilio-node/blob/main/src/webhooks/webhooks.ts)',
    Effect.fnUntraced(function* ({ signedTarget, requestTarget, status }) {
        const { hostname, port, origin } = yield* serve(Twilio.layerReceiver({ path: '/in', secrets: [Redacted.make(twilioSecret)], handle: () => Effect.void }));
        const headers = { 'content-type': Twilio.contentType, 'x-twilio-signature': createHmac('sha1', twilioSecret).update(`${origin}${signedTarget}`).digest('base64') };
        const responseStatus = yield* Effect.callback<number | undefined>((resume) => {
            new ClientRequest({ hostname, port, path: requestTarget, method: 'POST', headers }, (response) => {
                resume(Effect.sync(() => response.resume().statusCode));
            }).end();
        });
        assert.strictEqual(responseStatus, status);
    }, Effect.provide(layer)),
);

it.effect.each([
    { settings: 'key=webhooks_sharedkey_1,algorithm=HMAC_SHA256', signature: 'TQUjxrRFiTb8eeMIIoINyWunuJwyY9HCS/Dl/kiFVQE=', answer: 'accepted' },
    { settings: 'key=webhooks_sharedkey_2,algorithm=HMAC_SHA256', signature: 'TQUjxrRFiTb8eeMIIoINyWunuJwyY9HCS/Dl/kiFVQE=', answer: 'Mismatch' },
    { settings: 'key=webhooks_sharedkey_1,algorithm=HMAC_SHA512', signature: 'TQUjxrRFiTb8eeMIIoINyWunuJwyY9HCS/Dl/kiFVQE=', answer: 'Mismatch' },
    { settings: 'key=webhooks_sharedkey_1', signature: 'zwuhMYqAZk4xAAD3XtrpNUDOE6M=', answer: 'accepted' },
    { settings: 'key=webhooks_sharedkey_1,algorithm=HMAC_SHA512', signature: 'zwuhMYqAZk4xAAD3XtrpNUDOE6M=', answer: 'Mismatch' },
    { settings: undefined, signature: 'zwuhMYqAZk4xAAD3XtrpNUDOE6M=', answer: 'Mismatch' },
])(
    'Twilio answers $answer to a request whose settings are $settings, from the shared key and algorithm they name',
    Effect.fnUntraced(function* ({ settings, signature, answer }) {
        const { verify } = yield* TwilioScheme.loadVerifier([Redacted.make('account-auth-token'), { keyid: 'webhooks_sharedkey_1', key: Redacted.make(twilioSecret) }]);
        const request = HttpClientRequest.setHeaders(jsonPost(twilioJsonUrl, providerBody), { 'x-twilio-signature': signature, 'x-twilio-webhooks-signature-settings': settings });
        assert.strictEqual(yield* outcome(verify(HttpServerRequest.fromClientRequest(request))), answer);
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
        const { verify } = yield* TwilioScheme.loadVerifier([Redacted.make(twilioSecret)]);
        const failure = yield* Effect.flip(verify(HttpServerRequest.fromClientRequest(request)));
        assertInstanceOf(failure, HttpError);
        assert.deepStrictEqual([failure.reason._tag, failure.subject], [reason, subject]);
    }, Effect.provide(layer)),
);

it.effect(
    'Twilio excludes the URL fragment when signing a GET (independent Python hmac URL-only vector)',
    Effect.fnUntraced(function* () {
        const key = Redacted.make(twilioSecret);
        const [{ sign }, { verify }] = yield* Effect.all([TwilioScheme.loadSigner([key]), TwilioScheme.loadVerifier([key])]);
        const request = HttpClientRequest.get(twilioUrl, { urlParams: { foo: '1' } });
        const signature = 'j6HjpnDXSY8aXEnYAqcCca8lMK4=';
        assertSome(Headers.get((yield* sign(HttpClientRequest.setHash(request, 'local-fragment'), emptyNonce)).headers, 'x-twilio-signature'), signature);
        yield* request.pipe(HttpClientRequest.setHeader('x-twilio-signature', signature), HttpServerRequest.fromClientRequest, verify);
    }, Effect.provide(layer)),
);

it.effect.each([
    { algorithm: undefined, name: 'HMAC-SHA1', signature: 'zwuhMYqAZk4xAAD3XtrpNUDOE6M=', settings: undefined },
    { algorithm: 'HMAC_SHA256', name: 'HMAC-SHA256', signature: 'TQUjxrRFiTb8eeMIIoINyWunuJwyY9HCS/Dl/kiFVQE=', settings: 'algorithm=HMAC_SHA256' },
] as const)(
    `Twilio JSON $name matches an independent Python hmac and hashlib bodySHA256 vector (${twilioDocs})`,
    Effect.fnUntraced(function* ({ algorithm, signature, settings }) {
        const [{ sign }, { verify }] = yield* Effect.all([TwilioScheme.loadSigner([{ algorithm, key: Redacted.make(twilioSecret) }]), TwilioScheme.loadVerifier([Redacted.make(twilioSecret)])]);
        const request = jsonPost(twilioJsonUrl, providerBody);
        const reference = HttpClientRequest.setHeaders(request, { 'x-twilio-signature': signature, 'x-twilio-webhooks-signature-settings': settings });
        assert.deepStrictEqual((yield* sign(request, emptyNonce)).headers, reference.headers);
        yield* verify(HttpServerRequest.fromClientRequest(reference));
        const changeFailure = yield* reference.pipe(HttpClientRequest.bodyUint8Array(encoder.encode('{"other":1}'), 'application/json'), HttpServerRequest.fromClientRequest, verify, Effect.flip);
        assertInstanceOf(changeFailure, HttpError);
        assert.deepStrictEqual([changeFailure.reason._tag, changeFailure.subject], ['Mismatch', 'bodySHA256']);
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
        const { sign } = yield* TwilioScheme.loadSigner([Redacted.make(twilioSecret)]);
        assert.strictEqual((yield* Effect.flip(sign(request, emptyNonce)))._tag, 'IllegalArgumentError');
    }, Effect.provide(layer)),
);
