import { assert, it } from '@effect/vitest';
import type { HttpError } from '@rasm/http/errors';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { Array, Effect, Function, type Record } from 'effect';
import { HttpEffect, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const refusal = (check: Effect.Effect<void, HttpError, HttpServerRequest.HttpServerRequest>, { method = 'GET', headers }: { readonly method?: string; readonly headers: Record.ReadonlyRecord<string, string> }) =>
    check.pipe(Effect.match({ onFailure: ({ reason }) => reason, onSuccess: Function.constUndefined }), Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://app.example/submit', { method, headers: { host: 'app.example', ...headers } }))));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { method: 'GET', headers: { 'sec-fetch-site': 'cross-site' }, reason: undefined },
    { method: 'POST', headers: {}, reason: undefined },
    { method: 'POST', headers: { 'sec-fetch-site': 'same-origin' }, reason: undefined },
    { method: 'POST', headers: { 'sec-fetch-site': 'none' }, reason: undefined },
    { method: 'POST', headers: { 'sec-fetch-site': 'cross-site', origin: 'https://trusted.example' }, reason: undefined },
    { method: 'POST', headers: { origin: 'https://app.example' }, reason: undefined },
    { method: 'POST', headers: { 'sec-fetch-site': 'cross-site' }, reason: { _tag: 'DisallowedOrigin', site: 'cross-site' } },
    { method: 'POST', headers: { 'sec-fetch-site': 'same-site' }, reason: { _tag: 'DisallowedOrigin', site: 'same-site' } },
    { method: 'POST', headers: { origin: 'https://evil.example' }, reason: { _tag: 'DisallowedOrigin', origin: 'https://evil.example' } },
    { method: 'POST', headers: { origin: 'http://app.example' }, reason: { _tag: 'DisallowedOrigin', origin: 'http://app.example' } },
    { method: 'POST', headers: { origin: 'null' }, reason: { _tag: 'DisallowedOrigin', origin: 'null' } },
    { method: 'POST', headers: { 'sec-fetch-site': 'bogus' }, reason: { _tag: 'DisallowedOrigin' } },
] as const)(
    'checkCrossOrigin answers $method with $headers with reason $reason',
    Effect.fnUntraced(function* ({ method, headers, reason }) {
        const policy = OriginPolicy.make({ trustedOrigins: ['https://trusted.example/path'] });
        assert.deepStrictEqual(yield* refusal(policy.checkCrossOrigin(), { method, headers }), reason);
    }),
);

it.effect.each([
    { method: 'POST', site: 'same-site', reason: undefined },
    { method: 'GET', site: 'cross-site', reason: { _tag: 'DisallowedOrigin', site: 'cross-site' } },
] as const)(
    'checkCrossOrigin allowing same-site requests and no safe method answers $method from $site with reason $reason',
    Effect.fnUntraced(function* ({ method, site, reason }) {
        const policy = OriginPolicy.make({ allowSameSite: true, safeMethods: [] });
        assert.deepStrictEqual(yield* refusal(policy.checkCrossOrigin(), { method, headers: { 'sec-fetch-site': site } }), reason);
    }),
);

it.effect.each([
    { headers: { origin: 'https://app.example' }, reason: undefined },
    { headers: { origin: 'https://partner.example' }, reason: undefined },
    { headers: { origin: 'https://other.example' }, reason: { _tag: 'DisallowedOrigin', origin: 'https://other.example' } },
    { headers: { origin: 'null' }, reason: { _tag: 'DisallowedOrigin', origin: 'null' } },
    { headers: {}, reason: { _tag: 'DisallowedOrigin' } },
] as const)(
    'checkUpgrade answers $headers with reason $reason',
    Effect.fnUntraced(function* ({ headers, reason }) {
        const policy = OriginPolicy.make({ trustedOrigins: ['https://partner.example'] });
        assert.deepStrictEqual(yield* refusal(policy.checkUpgrade(), { headers }), reason);
    }),
);

it.effect.each(['API.Example', 'bücher.example', '192.0.2.10', '[2001:DB8::1]'])(
    'checkAuthority admits %s on the port a policy states and on no other, over http and https',
    Effect.fnUntraced(function* (name) {
        const ports = [80, 443, 8443];
        const asked = Array.cartesian(['http', 'https'], Array.cartesian(ports, ports));
        const admitted = yield* Effect.forEach(asked, ([scheme, [stated, port]]) => {
            const { host, href } = new URL(`${scheme}://${name}:${port}/`);
            return OriginPolicy.make({ hosts: [`${name}:${stated}`] })
                .checkAuthority()
                .pipe(Effect.isSuccess, Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request(href, { headers: { host } }))));
        });
        assert.deepStrictEqual(
            admitted,
            asked.map(([, [stated, port]]) => stated === port),
        );
    }),
);

it.effect.each([
    { host: 'app.example', reason: undefined },
    { host: 'app.example:9443', reason: undefined },
    { host: 'one.tenants.example', reason: undefined },
    { host: 'tenants.example', reason: { _tag: 'DisallowedAuthority', authority: 'tenants.example' } },
    { host: 'app.example.evil.example', reason: { _tag: 'DisallowedAuthority', authority: 'app.example.evil.example' } },
] as const)(
    'checkAuthority answers host $host with reason $reason under a host of any port and the subdomains of another',
    Effect.fnUntraced(function* ({ host, reason }) {
        const policy = OriginPolicy.make({ hosts: ['app.example', '.tenants.example'] });
        assert.deepStrictEqual(yield* refusal(policy.checkAuthority(), { headers: { host } }), reason);
    }),
);

it.effect.each([
    { request: 'a form from a foreign page', init: { method: 'POST', headers: { host: 'app.example', origin: 'https://evil.example' } }, status: 403 },
    { request: 'a WebSocket from a foreign page', init: { headers: { host: 'app.example', upgrade: 'WebSocket', origin: 'https://evil.example' } }, status: 403 },
    { request: 'a WebSocket without an origin', init: { headers: { host: 'app.example', upgrade: 'websocket' } }, status: 403 },
    { request: 'a page of another host', init: { headers: { host: 'rebind.example' } }, status: 403 },
    { request: 'a page', init: { headers: { host: 'app.example', origin: 'https://evil.example' } }, status: 204 },
    { request: 'a WebSocket of its own page', init: { headers: { host: 'app.example', upgrade: 'websocket', origin: 'https://app.example' } }, status: 204 },
])(
    'answers $request with $status, in its middleware and in a handler that checks for itself',
    Effect.fnUntraced(function* ({ init, status }) {
        const policy = OriginPolicy.make({ hosts: ['app.example'] });
        const app = Effect.succeed(HttpServerResponse.empty());
        const handlers = [policy.middleware()(app), Effect.andThen(Effect.andThen(policy.checkAuthority(), policy.checkCrossOrigin()), app)];
        const statuses = yield* Effect.forEach(handlers, (handler) =>
            Effect.map(
                Effect.promise(() => HttpEffect.toWebHandler(handler)(new Request('https://app.example/', init))),
                (response) => response.status,
            ),
        );
        assert.deepStrictEqual(statuses, [status, status]);
    }),
);
