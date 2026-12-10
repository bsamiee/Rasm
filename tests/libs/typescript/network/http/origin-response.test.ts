import { assert, it } from '@effect/vitest';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Duration, Effect, Option, Record } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Headers, HttpEffect, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CROSS_ORIGIN_CASES = [
    { label: 'safe GET with cross-site', method: 'GET', headers: { 'sec-fetch-site': 'cross-site' }, expected: 'allowed' },
    { label: 'POST same-origin', method: 'POST', headers: { 'sec-fetch-site': 'same-origin' }, expected: 'allowed' },
    { label: 'POST none', method: 'POST', headers: { 'sec-fetch-site': 'none' }, expected: 'allowed' },
    { label: 'POST cross-site', method: 'POST', headers: { 'sec-fetch-site': 'cross-site' }, expected: 'Origin' },
    { label: 'POST same-site blocked by default', method: 'POST', headers: { 'sec-fetch-site': 'same-site' }, expected: 'Origin' },
    { label: 'POST trusted origin overrides cross-site', method: 'POST', headers: { 'sec-fetch-site': 'cross-site', origin: 'https://trusted.example' }, expected: 'allowed' },
    { label: 'POST matching origin without fetch metadata', method: 'POST', headers: { origin: 'https://app.example' }, expected: 'allowed' },
    { label: 'POST foreign origin without fetch metadata', method: 'POST', headers: { origin: 'https://evil.example' }, expected: 'Origin' },
    { label: 'POST invalid sec-fetch-site value', method: 'POST', headers: { 'sec-fetch-site': 'bogus' }, expected: 'Origin' },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeRequest = (url: string, init?: RequestInit) => {
    const parsed = new URL(url);
    const headers = new globalThis.Headers(init?.headers);
    return HttpServerRequest.fromWeb(new Request(url, { ...init, headers: headers.has('host') ? headers : { ...Record.fromEntries([...headers.entries()]), host: parsed.host } }));
};

const runCheck = (effect: Effect.Effect<void, { readonly reason: { readonly _tag: string } }, HttpServerRequest.HttpServerRequest>, request: HttpServerRequest.HttpServerRequest) =>
    effect.pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, request), Effect.match({ onSuccess: () => 'allowed', onFailure: ({ reason }) => reason._tag }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(CROSS_ORIGIN_CASES)(
    'OriginPolicy.checkCrossOrigin handles $label ($expected)',
    Effect.fnUntraced(function* ({ method, headers, expected }) {
        const policy = OriginPolicy.make({ trustedOrigins: ['https://trusted.example/path'] });
        const result = yield* runCheck(policy.checkCrossOrigin(), makeRequest('https://app.example/submit', { method, headers }));
        assert.strictEqual(result, expected);
    }),
);

it.effect.each([
    { method: 'POST', site: 'same-site', expected: 'allowed' },
    { method: 'GET', site: 'cross-site', expected: 'Origin' },
])(
    'OriginPolicy with allowSameSite and no safe methods handles $method $site as $expected',
    Effect.fnUntraced(function* ({ method, site, expected }) {
        const policy = OriginPolicy.make({ allowSameSite: true, safeMethods: [] });
        assert.strictEqual(yield* runCheck(policy.checkCrossOrigin(), makeRequest('https://app.example/a', { method, headers: { 'sec-fetch-site': site } })), expected);
    }),
);

it.effect.each([
    { origin: 'https://app.example', expected: 'allowed' },
    { origin: 'https://partner.example', expected: 'allowed' },
    { origin: 'https://other.example', expected: 'Origin' },
    { origin: 'null', expected: 'Origin' },
    { origin: undefined, expected: 'Origin' },
])(
    'OriginPolicy.checkUpgrade handles $origin as $expected',
    Effect.fnUntraced(function* ({ origin, expected }) {
        const policy = OriginPolicy.make({ trustedOrigins: ['https://partner.example'] });
        assert.strictEqual(yield* runCheck(policy.checkUpgrade(), makeRequest('https://app.example/ws', { headers: Record.getSomes({ origin: Option.fromUndefinedOr(origin) }) })), expected);
    }),
);

it.effect.each([
    { url: 'https://app.example/x', expected: 'allowed' },
    { url: 'https://api.example:8443/x', expected: 'allowed' },
    { url: 'https://api.example:443/x', expected: 'Authority' },
    { url: 'https://other.example/x', expected: 'Authority' },
])(
    'OriginPolicy.checkAuthority handles $url as $expected',
    Effect.fnUntraced(function* ({ url, expected }) {
        const policy = OriginPolicy.make({ hosts: ['app.example', 'api.example:8443'] });
        assert.strictEqual(yield* runCheck(policy.checkAuthority(), makeRequest(url)), expected);
    }),
);

it('merges CSP sources without duplicate or contradictory none sources', () => {
    const merged = ResponsePolicy.mergeContentSecurity({ 'default-src': ["'none'"], 'script-src': ["'self'", 'https://assets.example'], 'object-src': ["'self'"], sandbox: true }, { 'default-src': ["'self'"], 'script-src': ["'self'", 'https://cdn.example'], 'object-src': ["'none'"], 'upgrade-insecure-requests': true });
    assert.deepStrictEqual(merged, {
        'default-src': ["'self'"],
        'script-src': ["'self'", 'https://assets.example', 'https://cdn.example'],
        'object-src': [],
        sandbox: true,
        'upgrade-insecure-requests': true,
    });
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
        const policy = ResponsePolicy.make({
            contentSecurity: { 'default-src': ["'self'"], 'script-src': ["'self'"], 'style-src-elem': ['https://styles.example'] },
            nonceStyles: true,
        });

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
    'ResponsePolicy middleware preserves existing response headers and provides noStore and clearSiteData helpers',
    Effect.fnUntraced(function* () {
        const policy = ResponsePolicy.make({ frameOptions: 'DENY', hsts: { maxAge: Duration.seconds(60) } });
        const webHandler = HttpEffect.toWebHandler(policy.middleware()(HttpServerResponse.text('ok', { headers: { 'x-frame-options': 'SAMEORIGIN' } }).pipe(Effect.succeed)));
        const response = yield* Effect.promise(() => webHandler(new Request('https://app.example/', { headers: { host: 'app.example' } })));

        assert.strictEqual(response.headers.get('x-frame-options'), 'SAMEORIGIN');
        assert.strictEqual(response.headers.get('x-content-type-options'), 'nosniff');
        assert.strictEqual(response.headers.get('strict-transport-security'), 'max-age=60');

        const cleared = HttpServerResponse.empty().pipe(ResponsePolicy.withNoStore, ResponsePolicy.withClearSiteData);
        assert.strictEqual(Option.getOrUndefined(Headers.get(cleared.headers, 'cache-control')), 'private, no-store');
        assert.strictEqual(Option.getOrUndefined(Headers.get(cleared.headers, 'clear-site-data')), '"cookies", "storage", "cache"');
    }),
);
