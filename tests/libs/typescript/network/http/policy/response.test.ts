import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Duration, Effect, Option, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpEffect, HttpServerResponse } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it('mergeContentSecurity unions sources and lets none on either side give way to the override', () => {
    const merged = ResponsePolicy.mergeContentSecurity({ 'default-src': ["'none'"], 'script-src': ["'self'", 'https://assets.example'], 'object-src': ["'self'"], sandbox: true }, { 'default-src': ["'self'"], 'script-src': ["'self'", 'https://cdn.example'], 'object-src': ["'none'"], 'upgrade-insecure-requests': true });
    assert.deepStrictEqual(merged, { 'default-src': ["'self'"], 'script-src': ["'self'", 'https://assets.example', 'https://cdn.example'], 'object-src': [], sandbox: true, 'upgrade-insecure-requests': true });
});

it.each([
    { scheme: 'https', expected: 'max-age=31536000; includeSubDomains; preload' },
    { scheme: 'http', expected: undefined },
] as const)('headers sends $expected as Strict-Transport-Security over $scheme', ({ scheme, expected }) => {
    const policy = ResponsePolicy.make({ hsts: { maxAge: Duration.days(365), includeSubDomains: true, preload: true } });
    assert.strictEqual(policy.headers(scheme)['Strict-Transport-Security'], expected);
});

it('headers serializes allowlists, endpoints, and content security directives', () => {
    const policy = ResponsePolicy.make({
        permissionsPolicy: { camera: [], geolocation: ['self', 'https://maps.example'], fullscreen: ['*'] },
        reportingEndpoints: { default: new URL('https://reports.example/csp') },
        contentSecurity: { 'default-src': ["'self'", 'https://cdn.example'], 'object-src': [], sandbox: ['allow-scripts', 'allow-forms'], 'upgrade-insecure-requests': true, 'report-to': 'default' },
    });
    assert.deepStrictEqual(Struct.pick(policy.headers('https'), ['Permissions-Policy', 'Reporting-Endpoints', 'Content-Security-Policy']), {
        'Permissions-Policy': 'camera=(), geolocation=(self "https://maps.example"), fullscreen=(*)',
        'Reporting-Endpoints': 'default="https://reports.example/csp"',
        'Content-Security-Policy': "default-src 'self' https://cdn.example; object-src 'none'; sandbox allow-scripts allow-forms; upgrade-insecure-requests; report-to default",
    });
});

it.effect(
    'issue adds one nonce of 128 bits or more to script and style sources and keeps the sources each directive inherited',
    Effect.fnUntraced(function* () {
        const policy = ResponsePolicy.make({ contentSecurity: { 'default-src': ["'self'"], 'script-src': ["'none'"] }, nonceStyles: true });
        const { headers, nonces } = yield* policy.issue();
        const nonce = Option.getOrThrow(nonces.script);
        assert.isAtLeast(Uint8Array.fromBase64(nonce).length, 16);
        assert.strictEqual(headers['Content-Security-Policy'], `default-src 'self'; script-src 'nonce-${nonce}'; style-src-elem 'self' 'nonce-${nonce}'`);
        assert.notDeepEqual((yield* policy.issue()).nonces.script, nonces.script);
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it.effect(
    'issue makes no nonce without a content security policy',
    Effect.fnUntraced(function* () {
        assertNone((yield* ResponsePolicy.make({}).issue()).nonces.script);
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it.effect(
    'middleware adds its headers for the request scheme and keeps the headers a response already has',
    Effect.fnUntraced(function* () {
        const policy = ResponsePolicy.make({ frameOptions: 'DENY', hsts: { maxAge: Duration.minutes(1) } });
        const handle = HttpEffect.toWebHandler(policy.middleware()(Effect.succeed(HttpServerResponse.empty({ headers: { 'x-frame-options': 'SAMEORIGIN' } }))));
        const { headers } = yield* Effect.promise(() => handle(new Request('https://app.example/')));
        assert.deepStrictEqual([headers.get('x-frame-options'), headers.get('x-content-type-options'), headers.get('strict-transport-security')], ['SAMEORIGIN', 'nosniff', 'max-age=60']);
    }),
);
