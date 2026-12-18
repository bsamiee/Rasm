import { Buffer } from 'node:buffer';
import { generateKeyPairSync, sign } from 'node:crypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { CurrentUser } from '@rasm/web-hosting/auth/current-user';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Session } from '@rasm/web-hosting/auth/session';
import { HostingError } from '@rasm/web-hosting/errors';
import { Array, ConfigProvider, Duration, Effect, Function, Layer, Option, Schema } from 'effect';
import { SecureRandom, Signature } from 'effect/crypto';
import { Cookies, FetchHttpClient, Headers, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HttpApi, HttpApiBuilder, HttpApiEndpoint, HttpApiGroup } from 'effect/http-api';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEAM_DOMAIN = 'https://team.cloudflareaccess.com';
const CERTS = `${TEAM_DOMAIN}/cdn-cgi/access/certs`;
const AUDIENCE = 'aud-rasm-hosting-test';
const KEY_ID = 'cf-access-test-key-1';
const NOW_SECONDS = 1_750_000_000;
const JSON_UNKNOWN = Schema.fromJsonString(Schema.Unknown);
const RSA_PRIMARY = generateKeyPairSync('rsa', { modulusLength: 2048 });
const RSA_OTHER = generateKeyPairSync('rsa', { modulusLength: 2048 });
const SIGNED_KEYS = Response.json({ keys: [{ ...RSA_PRIMARY.publicKey.export({ format: 'jwk' }), kid: KEY_ID, alg: 'RS256', use: 'sig' }] });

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
    return `${header}.${body}.${sign('RSA-SHA256', Buffer.from(`${header}.${body}`), options.key ?? RSA_PRIMARY.privateKey).toString('base64url')}`;
};

const signedToLength = (length: number) => {
    const padded = (header: number, claim: number) => signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'sized', exp: NOW_SECONDS + 60, pad: 'p'.repeat(claim) }, { header: { pad: 'p'.repeat(header) } });
    const estimate = Math.floor(((length - padded(0, 0).length) * 3) / 4);
    return Option.getOrThrow(Array.findFirst(Array.cartesian(Array.range(0, 3), Array.range(estimate - 3, estimate + 3)), ([header, claim]) => padded(header, claim).length === length).pipe(Option.map(([header, claim]) => padded(header, claim))));
};

const accessPeer =
    (answer: (url: string) => Response): typeof fetch =>
    (input) =>
        Promise.resolve(answer(new Request(input).url));
const certsOnly = accessPeer((url) => (url === CERTS ? SIGNED_KEYS.clone() : new Response(null, { status: 404 })));

const baseEnvLayer = (config: Record<string, string>, fetch: typeof globalThis.fetch = certsOnly) =>
    Layer.mergeAll(Layer.provide(FetchHttpClient.layer, Layer.succeed(FetchHttpClient.Fetch, fetch)), Layer.provide(Signature.layerWebCrypto, SecureRandom.layerWebCrypto), ConfigProvider.layer(ConfigProvider.fromUnknown(config)));

const makeWebApp = (options: { readonly allowedEmails: readonly [string, ...string[]]; readonly config?: Record<string, string>; readonly development?: boolean }) => {
    const routes = HttpRouter.addAll([
        HttpRouter.route('GET', '/probe/session', Effect.map(Identity.session, HttpServerResponse.jsonUnsafe)),
        HttpRouter.route(
            'GET',
            '/probe/redacted',
            Headers.CurrentRedactedNames.use((names) => Effect.succeed(HttpServerResponse.jsonUnsafe([...names]))),
        ),
    ]);
    const api = HttpApiBuilder.layer(ProbeApi).pipe(Layer.provide(ProbeHandlers));
    const app = Layer.mergeAll(routes, api).pipe(Identity.provide({ allowedEmails: options.allowedEmails }, options.development === undefined ? undefined : { development: options.development }), Layer.provide(Layer.merge(HttpServer.layerServices, baseEnvLayer(options.config ?? {}))));
    return Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(app, { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );
};

const requestWithIdentity = <A, E>(effect: Effect.Effect<A, E, Identity | HttpServerRequest.HttpServerRequest>, options: { readonly request: Request; readonly allowedEmails: readonly [string, ...string[]]; readonly config?: Record<string, string>; readonly fetch?: typeof fetch }) => {
    const identityLayer = Layer.effect(Identity, Identity.make({ allowedEmails: options.allowedEmails })).pipe(Layer.provide(baseEnvLayer(options.config ?? {}, options.fetch)));
    return effect.pipe(Effect.provide(Layer.merge(identityLayer, Layer.succeed(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(options.request)))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'fails closed with Unconfigured when access is absent outside development and allowedEmails is non-empty',
    Effect.fnUntraced(function* () {
        const failure = yield* Identity.make({ allowedEmails: ['alice@example.com'] }).pipe(Effect.scoped, Effect.provide(baseEnvLayer({})), Effect.flip);
        assertInstanceOf(failure, HostingError);
        assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Unconfigured', subject: 'Identity' });
    }),
);

it.effect(
    'reads every request as signed out and unauthorized when access is unconfigured with an empty allowlist',
    Effect.fnUntraced(function* () {
        const options = { request: new Request('https://app.example/'), allowedEmails: ['fallback@example.com'], config: { ALLOWED: '[]' } } as const;
        const [session, signedIn, allowed] = yield* Effect.all([requestWithIdentity(Identity.session, options), requestWithIdentity(Effect.flip(Identity.requireSignedIn), options), requestWithIdentity(Effect.flip(Identity.requireAllowed), options)]);
        assert.deepStrictEqual([session, signedIn._tag, allowed._tag], ['signedOut', 'Unauthorized', 'Unauthorized']);
    }),
);

it.effect.each([
    { label: 'an http teamDomain', provider: { _tag: 'CloudflareAccess' as const, teamDomain: 'http://team.cloudflareaccess.com', audience: AUDIENCE } },
    { label: 'a teamDomain with a path', provider: { _tag: 'CloudflareAccess' as const, teamDomain: `${TEAM_DOMAIN}/extra`, audience: AUDIENCE } },
    { label: 'one header for id and email', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'x-user', logout: '/out' } },
    { label: 'one header for name and id', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', name: 'x-user', logout: '/out' } },
    { label: 'one header for name and email', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', name: 'x-email', logout: '/out' } },
    { label: 'a protocol-relative logout', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', logout: '//evil.example/out' } },
    { label: 'an http logout', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', logout: 'http://evil.example/out' } },
    { label: 'a logout with a control character', provider: { _tag: 'ForwardAuth' as const, id: 'X-User', email: 'X-Email', logout: '/out\nSet-Cookie: a=1' } },
])(
    'encodeEnv refuses a provider with $label',
    Effect.fnUntraced(function* ({ provider }) {
        assert.strictEqual((yield* Effect.flip(Identity.encodeEnv(provider)))._tag, 'SchemaError');
    }),
);

it.effect(
    'encodeEnv normalizes a bare teamDomain host and ForwardAuth header casing',
    Effect.fnUntraced(function* () {
        const cf = yield* Identity.encodeEnv({ _tag: 'CloudflareAccess', teamDomain: 'team.cloudflareaccess.com', audience: AUDIENCE }, ['Alice@Example.com']);
        const forward = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-User', email: 'X-Auth-Email', name: 'X-Auth-Name', logout: '/logout' });
        const decoded = yield* Effect.forEach([cf.ACCESS, cf.ALLOWED ?? '[]', forward.ACCESS], (encoded) => Schema.decodeEffect(JSON_UNKNOWN)(encoded));
        assert.deepStrictEqual(
            { decoded, forwardAllowed: forward.ALLOWED },
            { decoded: [{ _tag: 'CloudflareAccess', teamDomain: `${TEAM_DOMAIN}/`, audience: AUDIENCE }, ['Alice@Example.com'], { _tag: 'ForwardAuth', id: 'x-auth-user', email: 'x-auth-email', name: 'x-auth-name', logout: '/logout' }], forwardAllowed: undefined },
        );
    }),
);

it.effect.each([
    { label: 'no identity', headers: {}, session: 'signedOut', signedIn: 401, allowed: 401 },
    { label: 'an empty id', headers: { 'x-auth-id': '', 'x-auth-email': 'owner@example.com' }, session: 'signedOut', signedIn: 401, allowed: 401 },
    { label: 'an email without an id', headers: { 'x-auth-email': 'owner@example.com' }, session: 'signedOut', signedIn: 401, allowed: 401 },
    { label: 'an id without an email', headers: { 'x-auth-id': 'guest' }, session: 'signedIn', signedIn: 200, allowed: 403 },
    { label: 'a guest outside the allowlist', headers: { 'x-auth-id': 'guest', 'x-auth-email': 'guest@example.com' }, session: 'signedIn', signedIn: 200, allowed: 403 },
    { label: 'an allowlisted owner in other letter case', headers: { 'x-auth-id': 'owner', 'x-auth-email': 'OWNER@Example.COM' }, session: 'allowed', signedIn: 200, allowed: 200 },
])(
    'ForwardAuth reads $label as $session, answering $signedIn to a signed-in route and $allowed to an allowlisted one',
    Effect.fnUntraced(function* (row) {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-Id', email: 'X-Auth-Email', logout: '/out' });
        const { handler } = yield* makeWebApp({ allowedEmails: ['owner@example.com'], config });
        const headers = { ...row.headers, 'sec-fetch-site': 'same-origin' };
        const [session, signedIn, allowed] = yield* Effect.promise(() =>
            Promise.all([handler(new Request('https://app.example/probe/session', { headers })).then((response) => response.json()), handler(new Request('https://app.example/api/signed-in', { headers })), handler(new Request('https://app.example/api/allowed', { method: 'POST', headers }))]),
        );
        assert.deepStrictEqual([session, signedIn.status, allowed.status], [row.session, row.signedIn, row.allowed]);
    }),
);

it.effect.each([
    { label: 'an allowlisted POST', path: '/api/allowed', method: 'POST', headers: { 'sec-fetch-site': 'same-origin', 'x-auth-id': 'u-1', 'x-auth-email': 'OWNER@Example.COM', 'x-auth-name': 'Owner' }, user: { id: 'u-1', email: 'OWNER@Example.COM', name: 'Owner' } },
    { label: 'a signed-in GET with an empty name', path: '/api/signed-in', method: 'GET', headers: { 'x-auth-id': 'u-2', 'x-auth-email': 'guest@example.com', 'x-auth-name': '' }, user: { id: 'u-2', email: 'guest@example.com' } },
])(
    'ForwardAuth answers $label with the user its headers name, uncached',
    Effect.fnUntraced(function* ({ path, method, headers, user }) {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-Id', email: 'X-Auth-Email', name: 'X-Auth-Name', logout: '/out' }, ['owner@example.com']);
        const { handler } = yield* makeWebApp({ allowedEmails: ['fallback@example.com'], config });
        const response = yield* Effect.promise(() => handler(new Request(`https://app.example${path}`, { method, headers })));
        assert.deepStrictEqual({ status: response.status, cache: response.headers.get('cache-control'), user: yield* Effect.promise(() => response.json()) }, { status: 200, cache: 'private, no-store', user });
    }),
);

it.effect(
    'ForwardAuth refuses a cross-site POST from an allowlisted user and redacts its identity headers',
    Effect.fnUntraced(function* () {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-Id', email: 'X-Auth-Email', name: 'X-Auth-Name', logout: '/out' }, ['owner@example.com']);
        const { handler } = yield* makeWebApp({ allowedEmails: ['fallback@example.com'], config });
        const crossSite = yield* Effect.promise(() => handler(new Request('https://app.example/api/allowed', { method: 'POST', headers: { 'sec-fetch-site': 'cross-site', 'x-auth-id': 'u-1', 'x-auth-email': 'owner@example.com' } })));
        const redacted = yield* Effect.promise(() => handler(new Request('https://app.example/probe/redacted')).then((response) => response.json())).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Schema.Array(Schema.String))));

        assert.strictEqual(crossSite.status, 403);
        assert.includeMembers([...redacted], ['x-auth-id', 'x-auth-email', 'x-auth-name']);
    }),
);

it.effect.each([
    { site: 'cross-site', refused: true, location: null, cleared: null },
    { site: 'same-origin', refused: false, location: 'https://sso.example/logout', cleared: '"cookies", "storage", "cache"' },
])(
    'ForwardAuth answers a $site sign-out with a redirect to $location',
    Effect.fnUntraced(function* ({ site, refused, location, cleared }) {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'X-Auth-Id', email: 'X-Auth-Email', logout: 'https://sso.example/logout' });
        const { handler } = yield* makeWebApp({ allowedEmails: ['owner@example.com'], config });
        const response = yield* Effect.promise(() => handler(new Request('https://app.example/signout', { headers: { 'sec-fetch-site': site } })));
        assert.deepStrictEqual([response.status >= 400, response.headers.get('location'), response.headers.get('clear-site-data')], [refused, location, cleared]);
    }),
);

it.effect.each([
    { label: 'a header token', headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'sub-1', email: 'Alice@Example.com', name: 'Alice', exp: NOW_SECONDS + 300 }) }), user: Option.some({ id: 'sub-1', email: Option.some('Alice@Example.com'), name: Option.some('Alice') }) },
    { label: 'a cookie service token', headers: () => ({ cookie: `CF_Authorization=${signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], common_name: 'service-token-1', exp: NOW_SECONDS + 300 })}` }), user: Option.some({ id: 'service-token-1', email: Option.none(), name: Option.none() }) },
    {
        label: 'a header token beside a cookie token',
        headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'from-header', exp: NOW_SECONDS + 300 }), cookie: `CF_Authorization=${signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'from-cookie', exp: NOW_SECONDS + 300 })}` }),
        user: Option.some({ id: 'from-header', email: Option.none(), name: Option.none() }),
    },
    { label: 'a token expired 29 seconds ago', headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'skewed', exp: NOW_SECONDS - 29 }) }), user: Option.some({ id: 'skewed', email: Option.none(), name: Option.none() }) },
    { label: 'a token expired 30 seconds ago', headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS - 30 }) }), user: Option.none() },
    { label: 'a token of 16384 characters', headers: () => ({ 'cf-access-jwt-assertion': signedToLength(16_384) }), user: Option.some({ id: 'sized', email: Option.none(), name: Option.none() }) },
    { label: 'a token of 16385 characters', headers: () => ({ 'cf-access-jwt-assertion': signedToLength(16_385) }), user: Option.none() },
    { label: 'a token for another audience', headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: ['wrong-aud'], sub: 'u', exp: NOW_SECONDS + 60 }) }), user: Option.none() },
    { label: 'a token from another issuer', headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: 'https://other.cloudflareaccess.com', aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 }) }), user: Option.none() },
    { label: 'a token without exp', headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u' }) }), user: Option.none() },
    { label: 'a token signed by an untrusted key', headers: () => ({ 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 }, { key: RSA_OTHER.privateKey }) }), user: Option.none() },
    { label: 'an unsigned token with alg none', headers: () => ({ 'cf-access-jwt-assertion': `${toBase64Url({ alg: 'none', typ: 'JWT', kid: KEY_ID })}.${toBase64Url({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'u', exp: NOW_SECONDS + 60 })}.` }), user: Option.none() },
])(
    'CloudflareAccess reads $label against the team keys',
    Effect.fnUntraced(function* ({ headers, user }) {
        yield* TestClock.setTime(NOW_SECONDS * 1000);
        const config = yield* Identity.encodeEnv({ _tag: 'CloudflareAccess', teamDomain: TEAM_DOMAIN, audience: AUDIENCE }, ['alice@example.com']);
        assert.deepStrictEqual(yield* requestWithIdentity(Identity.user, { request: new Request('https://app.example/', { headers: headers() }), allowedEmails: ['alice@example.com'], config }), user);
    }),
);

it.effect.each([
    { label: 'an outage of the certs endpoint', fetch: accessPeer(() => new Response('down', { status: 503 })) },
    { label: 'a certs endpoint redirecting off the team host to keys it would trust', fetch: accessPeer((url) => (url === CERTS ? new Response(null, { status: 302, headers: { location: 'https://sso.example/certs' } }) : SIGNED_KEYS.clone())) },
])(
    'CloudflareAccess answers ServiceUnavailable on $label',
    Effect.fnUntraced(function* ({ fetch }) {
        yield* TestClock.setTime(NOW_SECONDS * 1000);
        const config = yield* Identity.encodeEnv({ _tag: 'CloudflareAccess', teamDomain: TEAM_DOMAIN, audience: AUDIENCE }, ['alice@example.com']);
        const request = new Request('https://app.example/', { headers: { 'cf-access-jwt-assertion': signRs256({ iss: TEAM_DOMAIN, aud: [AUDIENCE], sub: 'sub-1', exp: NOW_SECONDS + 300 }) } });
        assert.strictEqual((yield* requestWithIdentity(Effect.flip(Identity.user), { request, allowedEmails: ['alice@example.com'], config, fetch }))._tag, 'ServiceUnavailable');
    }),
);

it.effect.each([
    { label: 'a cross-site sign-in', site: 'cross-site', body: 'email=dev%40example.com' },
    { label: 'a blank email', site: 'same-origin', body: 'email=%20%20' },
])(
    'development mode refuses $label, setting no cookie and no redirect',
    Effect.fnUntraced(function* ({ site, body }) {
        const { handler } = yield* makeWebApp({ allowedEmails: ['dev@example.com'], development: true });
        const response = yield* Effect.promise(() => handler(new Request('https://app.example/signin', { method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': site }, body })));
        assert.deepStrictEqual([response.status >= 400, response.headers.get('set-cookie'), response.headers.get('location')], [true, null, null]);
    }),
);

it.effect(
    'development mode signs in to the return path with a cookie that reads back as allowed, and signs out clearing it',
    Effect.fnUntraced(function* () {
        const { handler } = yield* makeWebApp({ allowedEmails: ['dev@example.com'], development: true });
        const form = { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': 'same-origin' };
        const signedIn = yield* Effect.promise(() => handler(new Request(`https://app.example${Session.signIn('/studio?view=grid')}`, { method: 'POST', headers: form, body: 'email=dev%40example.com' })));
        const setCookie = Cookies.fromSetCookie(signedIn.headers.get('set-cookie') ?? '');
        const cookie = Cookies.toCookieHeader(setCookie);
        const session = yield* Effect.promise(() => handler(new Request('https://app.example/probe/session', { headers: { cookie } })).then((response) => response.json()));
        const signedOut = yield* Effect.promise(() => handler(new Request('https://app.example/signout?return_to=%2Fgoodbye', { method: 'POST', headers: { 'sec-fetch-site': 'same-origin', cookie } })));

        assert.deepStrictEqual({ status: signedIn.status, location: signedIn.headers.get('location'), cookie: setCookie.cookies.map(({ options }) => [options?.httpOnly, options?.sameSite, options?.path]), session }, { status: 302, location: '/studio?view=grid', cookie: [[true, 'lax', '/']], session: 'allowed' });
        assert.deepStrictEqual(
            { status: signedOut.status, location: signedOut.headers.get('location'), cleared: signedOut.headers.get('clear-site-data'), cache: signedOut.headers.get('cache-control'), expired: Cookies.fromSetCookie(signedOut.headers.get('set-cookie') ?? '').cookies.map(({ options }) => options?.maxAge) },
            { status: 302, location: '/goodbye', cleared: '"cookies", "storage", "cache"', cache: 'private, no-store', expired: [Duration.zero] },
        );
    }),
);

it.effect.each([
    { label: 'a malformed development cookie', cookie: 'development-user=not-json' },
    { label: 'no cookie', cookie: '' },
])(
    'development mode reads $label as signed out',
    Effect.fnUntraced(function* ({ cookie }) {
        const { handler } = yield* makeWebApp({ allowedEmails: ['dev@example.com'], development: true });
        assert.strictEqual(yield* Effect.promise(() => handler(new Request('https://app.example/probe/session', { headers: { cookie } })).then((response) => response.json())), 'signedOut');
    }),
);

it.effect.each([
    { label: 'a local path with query and fragment', target: '/docs/sheet?tab=2#section', location: '/docs/sheet?tab=2#section' },
    { label: 'an external https URL', target: 'https://evil.example/steal', location: '/' },
    { label: 'a protocol-relative URL', target: '//evil.example/steal', location: '/' },
    { label: 'a dot segment before a protocol-relative path', target: '/.//evil.example/x', location: '/' },
    { label: 'a backslash authority', target: String.raw`/\evil.example`, location: '/' },
    { label: 'a javascript scheme', target: ['javascript', 'alert(1)'].join(':'), location: '/' },
    { label: 'a CRLF header injection', target: '/ok\r\nSet-Cookie: evil=1', location: '/' },
    { label: 'the local sentinel origin', target: 'http://local.invalid/steal', location: '/' },
])(
    'redirects back from sign-in to $location for $label',
    Effect.fnUntraced(function* ({ target, location }) {
        const config = yield* Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'x-id', email: 'x-email', logout: '/out' });
        const { handler } = yield* makeWebApp({ allowedEmails: ['a@example.com'], config });
        const response = yield* Effect.promise(() => handler(new Request(`https://app.example${Session.signIn(target)}`)));
        assert.deepStrictEqual([response.status, response.headers.get('location'), response.headers.get('cache-control')], [302, location, 'private, no-store']);
    }),
);
