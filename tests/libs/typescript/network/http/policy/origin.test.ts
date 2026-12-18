import { assert, it } from '@effect/vitest';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { Effect, Option, Record } from 'effect';
import { HttpServerRequest } from 'effect/http';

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
