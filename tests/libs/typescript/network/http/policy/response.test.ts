import { assert, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Config, ConfigProvider, Duration, Effect, Layer, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpEffect, HttpRouter, HttpServerResponse } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { scheme: 'https', expected: 'max-age=31536000; includeSubDomains; preload' },
    { scheme: 'http', expected: undefined },
] as const)('headers sends $expected as Strict-Transport-Security over $scheme', ({ scheme, expected }) => {
    const policy = ResponsePolicy.make({ strictTransportSecurity: { maxAge: Duration.days(365), includeSubDomains: true, preload: true } });
    assert.strictEqual(policy.headers(scheme)['Strict-Transport-Security'], expected);
});

it.each([
    { policy: {}, expected: ['strict-origin-when-cross-origin', '?1', 'DENY', undefined] },
    { policy: { referrerPolicy: false, originAgentCluster: false, frameOptions: false, crossOriginOpenerPolicy: 'noopener-allow-popups' }, expected: [undefined, '?0', undefined, 'noopener-allow-popups'] },
] as const)('headers states the opt-outs of $policy', ({ policy, expected }) => {
    const headers = ResponsePolicy.make(policy).headers('https');
    assert.deepStrictEqual<readonly (string | undefined)[]>(
        ['Referrer-Policy', 'Origin-Agent-Cluster', 'X-Frame-Options', 'Cross-Origin-Opener-Policy'].map((name) => headers[name]),
        expected,
    );
});

it('headers serializes allowlists, endpoints, and content security directives', () => {
    const policy = ResponsePolicy.make({
        permissionsPolicy: { camera: [], geolocation: ['self', 'https://maps.example'], fullscreen: ['*'] },
        reportingEndpoints: { default: new URL('https://reports.example/csp') },
        contentSecurityPolicy: { 'default-src': ["'self'", 'https://cdn.example'], 'object-src': [], sandbox: ['allow-scripts', 'allow-forms'], 'upgrade-insecure-requests': true, 'report-to': 'default' },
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
        const policy = ResponsePolicy.make({ contentSecurityPolicy: { 'default-src': ["'self'"], 'script-src': ["'none'"] }, nonceStyles: true });
        const { headers, nonces } = yield* policy.issue();
        const nonce = nonces.script;
        assertDefined(nonce);
        assert.isAtLeast(Uint8Array.fromBase64(nonce).length, 16);
        assert.strictEqual(headers['Content-Security-Policy'], `default-src 'self'; script-src 'nonce-${nonce}'; style-src-elem 'self' 'nonce-${nonce}'`);
        assert.notDeepEqual((yield* policy.issue()).nonces.script, nonces.script);
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it.effect(
    'issue makes no nonce without a content security policy',
    Effect.fnUntraced(function* () {
        assert.isUndefined((yield* ResponsePolicy.make({}).issue()).nonces.script);
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it.effect(
    'middleware adds its headers for the request scheme and keeps the headers a response already has',
    Effect.fnUntraced(function* () {
        const policy = ResponsePolicy.make({ frameOptions: 'DENY', strictTransportSecurity: { maxAge: Duration.minutes(1) } });
        const handle = HttpEffect.toWebHandler(policy.middleware()(Effect.succeed(HttpServerResponse.empty({ headers: { 'x-frame-options': 'SAMEORIGIN' } }))));
        const { headers } = yield* Effect.promise(() => handle(new Request('https://app.example/')));
        assert.deepStrictEqual([headers.get('x-frame-options'), headers.get('x-content-type-options'), headers.get('strict-transport-security')], ['SAMEORIGIN', 'nosniff', 'max-age=60']);
    }),
);

it.effect(
    'layerConfig reads a policy a deployment states, and sends its headers on a request another policy of the router refuses',
    Effect.fnUntraced(function* () {
        const settings = ConfigProvider.fromUnknown({ responses: { frameOptions: 'SAMEORIGIN', strictTransportSecurity: { maxAge: '2 days', preload: 'true' } } });
        const routes = Layer.mergeAll(ResponsePolicy.layerConfig(Config.schema(ResponsePolicy, 'responses')), OriginPolicy.layer({ trustedOrigins: [] }), HttpRouter.add('POST', '/', HttpServerResponse.empty()));
        const { handler, dispose } = HttpRouter.toWebHandler(Layer.provide(routes, ConfigProvider.layer(settings)), { disableLogger: true });
        yield* Effect.addFinalizer(() => Effect.promise(dispose));
        const { status, headers } = yield* Effect.promise(() => handler(new Request('https://app.example/', { method: 'POST', headers: { origin: 'https://evil.example' } })));
        assert.deepStrictEqual([status, headers.get('x-frame-options'), headers.get('strict-transport-security')], [403, 'SAMEORIGIN', 'max-age=172800; preload']);
    }),
);
