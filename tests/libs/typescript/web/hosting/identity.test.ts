import { Buffer } from 'node:buffer';
import { generateKeyPairSync, sign } from 'node:crypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertNone, assertSome } from '@effect/vitest/utils';
import { CurrentUser } from '@rasm/web-hosting/auth/current-user';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Session } from '@rasm/web-hosting/auth/session';
import { HostingError } from '@rasm/web-hosting/errors';
import { ConfigProvider, Effect, Function, Layer, Option, Schema } from 'effect';
import { SecureRandom, Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HttpApi, HttpApiBuilder, HttpApiEndpoint, HttpApiGroup } from 'effect/http-api';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEAM_DOMAIN = 'https://team.cloudflareaccess.com';
const AUDIENCE = 'aud-rasm-hosting-test';
const KEY_ID = 'cf-access-test-key-1';
const NOW_SECONDS = 1_750_000_000;

const RSA_PRIMARY = generateKeyPairSync('rsa', { modulusLength: 2048 });
const RSA_OTHER = generateKeyPairSync('rsa', { modulusLength: 2048 });
const PRIMARY_JWK = { ...RSA_PRIMARY.publicKey.export({ format: 'jwk' }), kid: KEY_ID, alg: 'RS256', use: 'sig' };
const JSON_UNKNOWN = Schema.fromJsonString(Schema.Unknown);
const STRING_ARRAY = Schema.Array(Schema.String);

const SAFE_REDIRECTS = [
    { target: '/dashboard', expected: '/dashboard' },
    { target: '/docs/sheet?tab=2#section', expected: '/docs/sheet?tab=2#section' },
    { target: '/', expected: '/' },
] as const;

const HOSTILE_REDIRECTS = [
    { label: 'external https URL', target: 'https://evil.example/steal' },
    { label: 'protocol-relative URL', target: '//evil.example/steal' },
    { label: 'triple-slash protocol bypass', target: '///evil.example/steal' },
    { label: 'backslash authority confusion', target: String.raw`/\evil.example` },
    { label: 'javascript scheme', target: ['javascript', 'alert(1)'].join(':') },
    { label: 'CRLF header injection', target: '/ok\r\nSet-Cookie: evil=1' },
    { label: 'NUL control character', target: '/ok\u0000next' },
    { label: 'local sentinel origin spoof', target: 'http://local.invalid/steal' },
] as const;

const INVALID_PROVIDERS = [
    { label: 'http teamDomain', provider: { _tag: 'CloudflareAccess' as const, teamDomain: 'http://team.cloudflareaccess.com', audience: AUDIENCE } },
    { label: 'teamDomain with path', provider: { _tag: 'CloudflareAccess' as const, teamDomain: `${TEAM_DOMAIN}/extra`, audience: AUDIENCE } },
    { label: 'ForwardAuth duplicate id and email', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'x-user', logout: '/out' } },
    { label: 'ForwardAuth duplicate name and id', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', name: 'x-user', logout: '/out' } },
    { label: 'ForwardAuth duplicate name and email', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', name: 'x-email', logout: '/out' } },
    { label: 'ForwardAuth protocol-relative logout', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', logout: '//evil.example/out' } },
    { label: 'ForwardAuth http logout', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', logout: 'http://evil.example/out' } },
    { label: 'ForwardAuth control char logout', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', logout: '/out\nSet-Cookie: a=1' } },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const ProbeApi = HttpApi.make('probe').add(
    HttpApiGroup.make('access')
        .add(HttpApiEndpoint.get('signedIn', '/api/signed-in', { success: CurrentUser.User }).middleware(CurrentUser.RequireSignedIn))
        .add(HttpApiEndpoint.post('allowed', '/api/allowed', { success: CurrentUser.User }).middleware(CurrentUser.RequireAllowed)),
);

const ProbeHandlers = HttpApiBuilder.group(ProbeApi, 'access', (handlers) => handlers.handle('signedIn', () => CurrentUser.useSync(Function.identity)).handle('allowed', () => CurrentUser.useSync(Function.identity)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const toBase64Url = (value: unknown) => Buffer.from(Schema.encodeSync(JSON_UNKNOWN)(value)).toString('base64url');

const signRs256 = (payload: Record<string, unknown>, options: { readonly key?: typeof RSA_PRIMARY.privateKey; readonly header?: Record<string, unknown> } = {}) => {
    const header = toBase64Url({ alg: 'RS256', typ: 'JWT', kid: KEY_ID, ...options.header });
    const body = toBase64Url(payload);
    const sig = sign('RSA-SHA256', Buffer.from(`${header}.${body}`), options.key ?? RSA_PRIMARY.privateKey).toString('base64url');
    return `${header}.${body}.${sig}`;
};

const jwksResponse = () => Promise.resolve(Response.json({ keys: [PRIMARY_JWK] }));

const baseEnvLayer = (config: Record<string, string>, fetchImpl: typeof fetch = jwksResponse) =>
    Layer.mergeAll(Layer.provide(FetchHttpClient.layer, Layer.succeed(FetchHttpClient.Fetch, fetchImpl)), Layer.provide(Signature.layerWebCrypto, SecureRandom.layerWebCrypto), ConfigProvider.layer(ConfigProvider.fromUnknown(config)));

const makeWebApp = (options: { readonly allowedEmails: readonly [string, ...string[]]; readonly config?: Record<string, string>; readonly development?: boolean; readonly fetchImpl?: typeof fetch }) => {
    const routes = HttpRouter.addAll([
        HttpRouter.route('GET', '/probe/session', Effect.map(Identity.session, HttpServerResponse.jsonUnsafe)),
        HttpRouter.route(
            'GET',
            '/probe/redacted',
            Headers.CurrentRedactedNames.use((names) => Effect.succeed(HttpServerResponse.jsonUnsafe([...names]))),
        ),
    ]);
    const api = HttpApiBuilder.layer(ProbeApi).pipe(Layer.provide(ProbeHandlers));
    const app = Layer.mergeAll(routes, api).pipe(Identity.provide({ allowedEmails: options.allowedEmails }, options.development === undefined ? undefined : { development: options.development }), Layer.provide(Layer.merge(HttpServer.layerServices, baseEnvLayer(options.config ?? {}, options.fetchImpl))));
    return Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(app, { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );
};

const requestWithIdentity = <A, E>(
    effect: Effect.Effect<A, E, Identity | HttpServerRequest.HttpServerRequest>,
    options: {
        readonly request: Request;
        readonly allowedEmails: readonly [string, ...string[]];
        readonly config?: Record<string, string>;
        readonly development?: boolean;
        readonly fetchImpl?: typeof fetch;
    },
) => {
    const identityLayer = Layer.effect(Identity, Identity.make({ allowedEmails: options.allowedEmails }, options.development === undefined ? undefined : { development: options.development })).pipe(Layer.provide(baseEnvLayer(options.config ?? {}, options.fetchImpl)));
    return effect.pipe(Effect.provide(Layer.merge(identityLayer, Layer.succeed(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(options.request)))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'fails closed with Unconfigured when access is absent outside development and allowedEmails is non-empty',
    Effect.fnUntraced(function* () {
        const failure = yield* Identity.make({ allowedEmails: ['alice@example.com'] }).pipe(Effect.scoped, Effect.provide(baseEnvLayer({})), Effect.flip);
        assertInstanceOf(failure, HostingError);
        assert.strictEqual(failure.reason._tag, 'Unconfigured');
        assert.strictEqual(failure.subject, 'Identity');
    }),
);

it.effect(
    'returns signedOut and Unauthorized when unconfigured with empty allowlist',
    Effect.fnUntraced(function* () {
        const request = new Request('https://app.example/');
        const session = yield* requestWithIdentity(Identity.session, { request, allowedEmails: ['fallback@example.com'], config: { ALLOWED: '[]' } });
        const signedInError = yield* requestWithIdentity(Effect.flip(Identity.requireSignedIn), { request, allowedEmails: ['fallback@example.com'], config: { ALLOWED: '[]' } });
        const allowedError = yield* requestWithIdentity(Effect.flip(Identity.requireAllowed), { request, allowedEmails: ['fallback@example.com'], config: { ALLOWED: '[]' } });
        assert.strictEqual(session, 'signedOut');
        assert.strictEqual(signedInError._tag, 'Unauthorized');
        assert.strictEqual(allowedError._tag, 'Unauthorized');
    }),
);

it.effect.each(INVALID_PROVIDERS)(
    'encodeEnv refuses $label',
    Effect.fnUntraced(function* ({ provider }) {
        const error = yield* Effect.flip(Identity.encodeEnv(provider));
        assert.strictEqual(error._tag, 'SchemaError');
    }),
);

it.effect(
    'encodeEnv normalizes bare teamDomain host and ForwardAuth header casing',
    Effect.fnUntraced(function* () {
        const cf = yield* Identity.encodeEnv({ _tag: 'CloudflareAccess', teamDomain: 'team.cloudflareaccess.com', audience: AUDIENCE }, ['Alice@Example.com']);
        const forward = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-User', email: 'X-Auth-Email', name: 'X-Auth-Name', logout: '/logout' });
        assert.deepStrictEqual(yield* Schema.decodeEffect(JSON_UNKNOWN)(cf.ACCESS), { _tag: 'CloudflareAccess', teamDomain: `${TEAM_DOMAIN}/`, audience: AUDIENCE });
        assert.deepStrictEqual(yield* Schema.decodeEffect(JSON_UNKNOWN)(cf.ALLOWED ?? '[]'), ['Alice@Example.com']);
        assert.deepStrictEqual(yield* Schema.decodeEffect(JSON_UNKNOWN)(forward.ACCESS), { _tag: 'ForwardAuth', id: 'x-auth-user', email: 'x-auth-email', name: 'x-auth-name', logout: '/logout' });
        assert.isUndefined(forward.ALLOWED);
    }),
);

it.effect(
    'ForwardAuth authenticates headers, enforces case-insensitive allowlist, redacts headers, and guards signout',
    Effect.fnUntraced(function* () {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-Id', email: 'X-Auth-Email', name: 'X-Auth-Name', logout: 'https://sso.example/logout' }, ['owner@example.com']);
        const { handler } = yield* makeWebApp({ allowedEmails: ['fallback@example.com'], config });

        const allowedReq = new Request('https://app.example/api/allowed', {
            method: 'POST',
            headers: { 'sec-fetch-site': 'same-origin', 'x-auth-id': 'u-1', 'x-auth-email': 'OWNER@Example.COM', 'x-auth-name': 'Owner' },
        });
        const allowedRes = yield* Effect.promise(() => handler(allowedReq));
        assert.strictEqual(allowedRes.status, 200);
        assert.strictEqual(allowedRes.headers.get('cache-control'), 'private, no-store');
        assert.deepStrictEqual(yield* Effect.promise(() => allowedRes.json()), { id: 'u-1', email: 'OWNER@Example.COM', name: 'Owner' });

        const signedInOnlyReq = new Request('https://app.example/api/allowed', {
            method: 'POST',
            headers: { 'sec-fetch-site': 'same-origin', 'x-auth-id': 'u-2', 'x-auth-email': 'fallback@example.com' },
        });
        assert.strictEqual((yield* Effect.promise(() => handler(signedInOnlyReq))).status, 403);

        const signedInEndpoint = yield* Effect.promise(() => handler(new Request('https://app.example/api/signed-in', { headers: { 'x-auth-id': 'u-2', 'x-auth-email': 'guest@example.com', 'x-auth-name': '' } })));
        assert.strictEqual(signedInEndpoint.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => signedInEndpoint.json()), { id: 'u-2', email: 'guest@example.com' });

        const missingId = yield* Effect.promise(() => handler(new Request('https://app.example/api/signed-in', { headers: { 'x-auth-email': 'owner@example.com' } })));
        assert.strictEqual(missingId.status, 401);

        const crossOriginPost = yield* Effect.promise(() =>
            handler(
                new Request('https://app.example/api/allowed', {
                    method: 'POST',
                    headers: { 'sec-fetch-site': 'cross-site', 'x-auth-id': 'u-1', 'x-auth-email': 'owner@example.com' },
                }),
            ),
        );
        assert.strictEqual(crossOriginPost.status, 403);

        const redacted = yield* Effect.promise(() => handler(new Request('https://app.example/probe/redacted')).then((response) => response.json())).pipe(Effect.flatMap(Schema.decodeUnknownEffect(STRING_ARRAY)));
        assert.includeMembers([...redacted], ['x-auth-id', 'x-auth-email', 'x-auth-name']);

        const crossOriginSignOut = yield* Effect.promise(() => handler(new Request('https://app.example/signout', { headers: { 'sec-fetch-site': 'cross-site' } })));
        assert.isAtLeast(crossOriginSignOut.status, 400);
        assert.isNull(crossOriginSignOut.headers.get('location'));
        assert.isNull(crossOriginSignOut.headers.get('clear-site-data'));

        const sameOriginSignOut = yield* Effect.promise(() => handler(new Request('https://app.example/signout', { headers: { 'sec-fetch-site': 'same-origin' } })));
        assert.strictEqual(sameOriginSignOut.status, 302);
        assert.strictEqual(sameOriginSignOut.headers.get('location'), 'https://sso.example/logout');
        assert.strictEqual(sameOriginSignOut.headers.get('cache-control'), 'private, no-store');
        assert.strictEqual(sameOriginSignOut.headers.get('clear-site-data'), '"cookies", "storage", "cache"');
    }),
);

it.effect.each([
    { label: 'no identity', headers: new globalThis.Headers(), session: 'signedOut', signedIn: 401, allowed: 401 },
    { label: 'empty id', headers: new globalThis.Headers({ 'x-auth-id': '', 'x-auth-email': 'owner@example.com' }), session: 'signedOut', signedIn: 401, allowed: 401 },
    { label: 'identity without email', headers: new globalThis.Headers({ 'x-auth-id': 'guest' }), session: 'signedIn', signedIn: 200, allowed: 403 },
    { label: 'authenticated guest', headers: new globalThis.Headers({ 'x-auth-id': 'guest', 'x-auth-email': 'guest@example.com' }), session: 'signedIn', signedIn: 200, allowed: 403 },
    { label: 'allowed owner', headers: new globalThis.Headers({ 'x-auth-id': 'owner', 'x-auth-email': 'OWNER@Example.COM' }), session: 'allowed', signedIn: 200, allowed: 200 },
])(
    'ForwardAuth distinguishes $label at session and authorization boundaries',
    Effect.fnUntraced(function* (row) {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-Id', email: 'X-Auth-Email', logout: '/out' });
        const { handler } = yield* makeWebApp({ allowedEmails: ['owner@example.com'], config });
        const headers = new globalThis.Headers(row.headers);
        headers.set('sec-fetch-site', 'same-origin');

        const [session, signedIn, allowed] = yield* Effect.all([
            Effect.promise(() => handler(new Request('https://app.example/probe/session', { headers }))),
            Effect.promise(() => handler(new Request('https://app.example/api/signed-in', { headers }))),
            Effect.promise(() => handler(new Request('https://app.example/api/allowed', { method: 'POST', headers }))),
        ]);
        assert.strictEqual(session.status, 200);
        assert.strictEqual(yield* Effect.promise(() => session.json()), row.session);
        assert.strictEqual(signedIn.status, row.signedIn);
        assert.strictEqual(allowed.status, row.allowed);
    }),
);

it.effect(
    'CloudflareAccess verifies RS256 JWT from header and cookie with header precedence and common_name fallback',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(NOW_SECONDS * 1000);
        const config = yield* Identity.encodeEnv({ _tag: 'CloudflareAccess', teamDomain: TEAM_DOMAIN, audience: AUDIENCE }, ['alice@example.com']);
        const fetchImpl = vi.fn<typeof fetch>(jwksResponse);

        const headerToken = signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'sub-1', email: 'Alice@Example.com', name: 'Alice', exp: NOW_SECONDS + 300 });
        const cookieToken = signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], common_name: 'service-token-1', exp: NOW_SECONDS + 300 });

        const fromHeader = yield* requestWithIdentity(Identity.user, {
            request: new Request('https://app.example/', { headers: { 'cf-access-jwt-assertion': headerToken, cookie: `CF_Authorization=${cookieToken}` } }),
            allowedEmails: ['alice@example.com'],
            config,
            fetchImpl,
        });
        assertSome(fromHeader, { id: 'sub-1', email: Option.some('Alice@Example.com'), name: Option.some('Alice') });
        assert.deepStrictEqual(
            fetchImpl.mock.calls.map(([input]) => new Request(input).url),
            [`${TEAM_DOMAIN}/cdn-cgi/access/certs`],
        );

        const fromCookie = yield* requestWithIdentity(Identity.user, {
            request: new Request('https://app.example/', { headers: { cookie: `CF_Authorization=${cookieToken}` } }),
            allowedEmails: ['alice@example.com'],
            config,
            fetchImpl,
        });
        assertSome(fromCookie, { id: 'service-token-1', email: Option.none(), name: Option.none() });

        const withinClockTolerance = signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'sub-skew', exp: NOW_SECONDS - 15 });
        const skewed = yield* requestWithIdentity(Identity.user, {
            request: new Request('https://app.example/', { headers: { 'cf-access-jwt-assertion': withinClockTolerance } }),
            allowedEmails: ['alice@example.com'],
            config,
            fetchImpl,
        });
        assertSome(skewed, { id: 'sub-skew', email: Option.none(), name: Option.none() });
    }),
);

it.effect.each([
    { label: 'oversized token (>16 KiB)', token: () => `${signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 })}.${'a'.repeat(16_400)}` },
    { label: 'wrong audience', token: () => signRs256({ iss: TEAM_DOMAIN, aud: ['wrong-aud'], sub: 'u', exp: NOW_SECONDS + 60 }) },
    { label: 'wrong issuer', token: () => signRs256({ iss: 'https://other.cloudflareaccess.com', aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 }) },
    { label: 'missing exp claim', token: () => signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u' }) },
    { label: 'expired past 30s tolerance', token: () => signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS - 31 }) },
    { label: 'signed by untrusted key', token: () => signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 }, { key: RSA_OTHER.privateKey }) },
    { label: 'disallowed algorithm none', token: () => `${toBase64Url({ alg: 'none', typ: 'JWT', kid: KEY_ID })}.${toBase64Url({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 })}.` },
    {
        label: 'tampered payload',
        token: () => {
            const [head, , sig] = signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 }).split('.');
            return `${head}.${toBase64Url({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'admin', exp: NOW_SECONDS + 60 })}.${sig}`;
        },
    },
])(
    'CloudflareAccess rejects $label as signedOut',
    Effect.fnUntraced(function* ({ token }) {
        yield* TestClock.setTime(NOW_SECONDS * 1000);
        const config = yield* Identity.encodeEnv({ _tag: 'CloudflareAccess', teamDomain: TEAM_DOMAIN, audience: AUDIENCE }, ['alice@example.com']);
        const user = yield* requestWithIdentity(Identity.user, {
            request: new Request('https://app.example/', { headers: { 'cf-access-jwt-assertion': token() } }),
            allowedEmails: ['alice@example.com'],
            config,
        });
        assertNone(user);
    }),
);

it.effect(
    'CloudflareAccess maps JWKS outage and off-host egress redirect to ServiceUnavailable',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(NOW_SECONDS * 1000);
        const config = yield* Identity.encodeEnv({ _tag: 'CloudflareAccess', teamDomain: TEAM_DOMAIN, audience: AUDIENCE }, ['alice@example.com']);
        const token = signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'sub-1', exp: NOW_SECONDS + 300 });

        const outage = yield* requestWithIdentity(Effect.flip(Identity.user), {
            request: new Request('https://app.example/', { headers: { 'cf-access-jwt-assertion': token } }),
            allowedEmails: ['alice@example.com'],
            config,
            fetchImpl: () => Promise.resolve(new Response('down', { status: 503 })),
        });
        assert.strictEqual(outage._tag, 'ServiceUnavailable');

        const redirectFetch = vi.fn<typeof fetch>(() => Promise.resolve(new Response(null, { status: 302, headers: { location: 'https://sso.example/certs' } })));
        const redirected = yield* requestWithIdentity(Effect.flip(Identity.user), {
            request: new Request('https://app.example/', { headers: { 'cf-access-jwt-assertion': token } }),
            allowedEmails: ['alice@example.com'],
            config,
            fetchImpl: redirectFetch,
        });
        assert.strictEqual(redirected._tag, 'ServiceUnavailable');
        assert.deepStrictEqual(
            redirectFetch.mock.calls.map(([input]) => new Request(input).url),
            [`${TEAM_DOMAIN}/cdn-cgi/access/certs`],
        );
    }),
);

it.effect(
    'development mode serves signin form, enforces CSRF on signin and signout, and roundtrips cookie',
    Effect.fnUntraced(function* () {
        const { handler } = yield* makeWebApp({ allowedEmails: ['dev@example.com'], development: true });

        const form = yield* Effect.promise(() => handler(new Request('https://app.example/signin')));
        assert.strictEqual(form.status, 200);
        assert.strictEqual(form.headers.get('cache-control'), 'private, no-store');
        assert.include(yield* Effect.promise(() => form.text()), 'dev@example.com');

        const csrfBlocked = yield* Effect.promise(() =>
            handler(
                new Request('https://app.example/signin', {
                    method: 'POST',
                    headers: { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': 'cross-site' },
                    body: 'email=dev%40example.com',
                }),
            ),
        );
        assert.isAtLeast(csrfBlocked.status, 400);
        assert.isNull(csrfBlocked.headers.get('set-cookie'));
        assert.isNull(csrfBlocked.headers.get('location'));

        const blankEmail = yield* Effect.promise(() =>
            handler(
                new Request('https://app.example/signin', {
                    method: 'POST',
                    headers: { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': 'same-origin' },
                    body: 'email=%20%20',
                }),
            ),
        );
        assert.strictEqual(blankEmail.status, 400);
        assert.isNull(blankEmail.headers.get('set-cookie'));
        assert.isNull(blankEmail.headers.get('location'));

        const signedIn = yield* Effect.promise(() =>
            handler(
                new Request(`https://app.example${Session.signIn('/studio?view=grid')}`, {
                    method: 'POST',
                    headers: { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': 'same-origin' },
                    body: 'email=dev%40example.com',
                }),
            ),
        );
        assert.strictEqual(signedIn.status, 302);
        assert.strictEqual(signedIn.headers.get('location'), '/studio?view=grid');
        const setCookie = yield* Effect.fromNullishOr(signedIn.headers.get('set-cookie'));
        assert.include(setCookie, 'HttpOnly');
        assert.include(setCookie, 'SameSite=Lax');
        assert.include(setCookie, 'Path=/');
        const cookiePair = setCookie.split(';')[0] ?? '';

        const session = yield* Effect.promise(() => handler(new Request('https://app.example/probe/session', { headers: { cookie: cookiePair } })).then((response) => response.json()));
        assert.strictEqual(session, 'allowed');

        const badCookie = yield* Effect.promise(() => handler(new Request('https://app.example/probe/session', { headers: { cookie: 'development-user=not-json' } })).then((response) => response.json()));
        assert.strictEqual(badCookie, 'signedOut');

        const signOutCrossSite = yield* Effect.promise(() => handler(new Request('https://app.example/signout', { method: 'POST', headers: { 'sec-fetch-site': 'cross-site' } })));
        assert.isAtLeast(signOutCrossSite.status, 400);
        assert.isNull(signOutCrossSite.headers.get('set-cookie'));
        assert.isNull(signOutCrossSite.headers.get('location'));
        assert.isNull(signOutCrossSite.headers.get('clear-site-data'));

        const signOutOk = yield* Effect.promise(() => handler(new Request('https://app.example/signout?return_to=%2Fgoodbye', { method: 'POST', headers: { 'sec-fetch-site': 'same-origin', cookie: cookiePair } })));
        assert.strictEqual(signOutOk.status, 302);
        assert.strictEqual(signOutOk.headers.get('location'), '/goodbye');
        assert.strictEqual(signOutOk.headers.get('clear-site-data'), '"cookies", "storage", "cache"');
        assert.strictEqual(signOutOk.headers.get('cache-control'), 'private, no-store');
        assert.include(signOutOk.headers.get('set-cookie') ?? '', 'Max-Age=0');
    }),
);

it.effect.each(SAFE_REDIRECTS)(
    'redirectBack preserves safe relative path $target',
    Effect.fnUntraced(function* ({ target, expected }) {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'x-id', email: 'x-email', logout: '/out' });
        const { handler } = yield* makeWebApp({ allowedEmails: ['a@example.com'], config });
        const response = yield* Effect.promise(() => handler(new Request(`https://app.example${Session.signIn(target)}`)));
        assert.strictEqual(response.status, 302);
        assert.strictEqual(response.headers.get('location'), expected);
        assert.strictEqual(response.headers.get('cache-control'), 'private, no-store');
    }),
);

it.effect.each(HOSTILE_REDIRECTS)(
    'redirectBack neutralizes $label to root',
    Effect.fnUntraced(function* ({ target }) {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'x-id', email: 'x-email', logout: '/out' });
        const { handler } = yield* makeWebApp({ allowedEmails: ['a@example.com'], config });
        const response = yield* Effect.promise(() => handler(new Request(`https://app.example${Session.signIn(target)}`)));
        assert.strictEqual(response.status, 302);
        assert.strictEqual(response.headers.get('location'), '/');
        assert.strictEqual(response.headers.get('cache-control'), 'private, no-store');
    }),
);
