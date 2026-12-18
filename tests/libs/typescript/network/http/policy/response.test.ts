import { assert, it } from '@effect/vitest';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Duration, Effect, Option, Record } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpEffect, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeRequest = (url: string, init?: RequestInit) => {
    const parsed = new URL(url);
    const headers = new globalThis.Headers(init?.headers);
    return HttpServerRequest.fromWeb(new Request(url, { ...init, headers: headers.has('host') ? headers : { ...Record.fromEntries([...headers.entries()]), host: parsed.host } }));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('merges CSP sources without duplicate or contradictory none sources', () => {
    const merged = ResponsePolicy.mergeContentSecurity({ 'default-src': ["'none'"], 'script-src': ["'self'", 'https://assets.example'], 'object-src': ["'self'"], sandbox: true }, { 'default-src': ["'self'"], 'script-src': ["'self'", 'https://cdn.example'], 'object-src': ["'none'"], 'upgrade-insecure-requests': true });
    assert.deepStrictEqual(merged, { 'default-src': ["'self'"], 'script-src': ["'self'", 'https://assets.example', 'https://cdn.example'], 'object-src': [], sandbox: true, 'upgrade-insecure-requests': true });
});

it('emits HSTS only for HTTPS and serializes security header values', () => {
    const policy = ResponsePolicy.make({
        coop: 'same-origin',
        corp: 'same-site',
        coep: 'require-corp',
        hsts: { maxAge: Duration.days(365), includeSubDomains: true, preload: true },
        permissionsPolicy: { camera: [], geolocation: ['self', 'https://maps.example'], fullscreen: ['*'] },
        reportingEndpoints: { default: new URL('https://reports.example/csp') },
        contentSecurity: ResponsePolicy.mergeContentSecurity({ 'default-src': ["'none'"], 'script-src': ["'self'"], 'object-src': [], sandbox: true, 'upgrade-insecure-requests': true }, { 'default-src': ["'self'"], 'img-src': ['https://cdn.example'], 'object-src': ["'none'"] }),
        nonceStyles: true,
    });

    const httpHeaders = policy.headers('http');
    const httpsHeaders = policy.headers('https');

    assert.isUndefined(httpHeaders['Strict-Transport-Security']);
    assert.strictEqual(httpsHeaders['Strict-Transport-Security'], 'max-age=31536000; includeSubDomains; preload');
    assert.strictEqual(httpsHeaders['X-Content-Type-Options'], 'nosniff');
    assert.strictEqual(httpsHeaders['X-Frame-Options'], 'DENY');
    assert.strictEqual(httpsHeaders['Origin-Agent-Cluster'], '?1');
    assert.strictEqual(httpsHeaders['Cross-Origin-Opener-Policy'], 'same-origin');
    assert.strictEqual(httpsHeaders['Cross-Origin-Resource-Policy'], 'same-site');
    assert.strictEqual(httpsHeaders['Cross-Origin-Embedder-Policy'], 'require-corp');
    assert.strictEqual(httpsHeaders['Permissions-Policy'], 'camera=(), geolocation=(self "https://maps.example"), fullscreen=(*)');
    assert.strictEqual(httpsHeaders['Reporting-Endpoints'], 'default="https://reports.example/csp"');
    assert.sameMembers(Option.getOrThrow(Record.get(httpsHeaders, 'Content-Security-Policy')).split('; '), ["default-src 'self'", "script-src 'self'", "object-src 'none'", 'sandbox', 'upgrade-insecure-requests', 'img-src https://cdn.example']);
});

it.effect(
    'ResponsePolicy issues matching CSP nonces and leaves them absent when CSP is disabled',
    Effect.fnUntraced(function* () {
        const policy = ResponsePolicy.make({ contentSecurity: { 'default-src': ["'self'"], 'script-src': ["'self'"], 'style-src-elem': ['https://styles.example'] }, nonceStyles: true });

        const issued = yield* policy.issue().pipe(Effect.provide(SecureRandom.layerWebCrypto), Effect.provideService(HttpServerRequest.HttpServerRequest, makeRequest('https://app.example/')));
        const scriptNonce = Option.getOrThrow(issued.nonces.script);
        const styleNonce = Option.getOrThrow(issued.nonces.style);
        assert.strictEqual(Uint8Array.fromBase64(scriptNonce).length, 16);
        assert.strictEqual(Uint8Array.fromBase64(styleNonce).length, 16);
        assert.sameMembers(Option.getOrThrow(Record.get(issued.headers, 'Content-Security-Policy')).split('; '), ["default-src 'self'", `script-src 'self' 'nonce-${scriptNonce}'`, `style-src-elem https://styles.example 'nonce-${styleNonce}'`]);

        const noCspIssued = yield* ResponsePolicy.make({}).issue().pipe(Effect.provide(SecureRandom.layerWebCrypto));
        assert.isTrue(Option.isNone(noCspIssued.nonces.script));
        assert.isTrue(Option.isNone(noCspIssued.nonces.style));
    }),
);

it.effect(
    'ResponsePolicy middleware preserves existing response headers',
    Effect.fnUntraced(function* () {
        const policy = ResponsePolicy.make({ frameOptions: 'DENY', hsts: { maxAge: Duration.seconds(60) } });
        const webHandler = HttpEffect.toWebHandler(policy.middleware()(HttpServerResponse.text('ok', { headers: { 'x-frame-options': 'SAMEORIGIN' } }).pipe(Effect.succeed)));
        const response = yield* Effect.promise(() => webHandler(new Request('https://app.example/', { headers: { host: 'app.example' } })));

        assert.strictEqual(response.headers.get('x-frame-options'), 'SAMEORIGIN');
        assert.strictEqual(response.headers.get('x-content-type-options'), 'nosniff');
        assert.strictEqual(response.headers.get('strict-transport-security'), 'max-age=60');
    }),
);
