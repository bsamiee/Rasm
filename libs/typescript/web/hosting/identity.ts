import { Cause, Config, Context, Duration, Effect, Function, Layer, Option, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpRouter, HttpServerRequest, HttpServerResponse, Template } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { Jwks, type JoseError, Jwt } from 'effect/jose';
import { HostingError } from '#/error';
import { Security } from '#/security';
import { Session } from '#/session';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOUDFLARE = { header: 'cf-access-jwt-assertion', cookie: 'CF_Authorization', algorithm: 'RS256', certs: '/cdn-cgi/access/certs', logout: '/cdn-cgi/access/logout', maxTokenLength: 16_384, clockTolerance: Duration.seconds(30) } as const;
const DEVELOPMENT = { cookie: 'development-user' } as const;
const ENV = { provider: 'ACCESS', allowed: 'ALLOWED' } as const;
const LOCAL_ORIGIN = 'https://local.invalid';
const SCHEME_PREFIX = /^[a-z][a-z\d+.-]*:/iu;
const BASE_REDACTED_HEADERS = ['authorization', 'cookie', 'set-cookie', 'x-api-key'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Header = Schema.NonEmptyString.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const Origin = Schema.NonEmptyString.pipe(
    Schema.decodeTo(Schema.URLFromString.check(Schema.makeFilter(({ href, origin, protocol }) => protocol === 'https:' && href === `${origin}/`, { expected: 'HTTPS origin or its host' })), {
        decode: SchemaGetter.transform((stated: string) => (SCHEME_PREFIX.test(stated) ? stated : `https://${stated}`)),
        encode: SchemaGetter.passthrough(),
    }),
);
const Logout = Schema.NonEmptyString.check(Schema.makeFilter((value) => (value.startsWith('/') && !value.startsWith('//')) || URL.parse(value)?.protocol === 'https:', { expected: 'relative path or HTTPS URL' }));
const Addresses = Schema.NonEmptyString.pipe(Schema.Array, Schema.fromJsonString);
const ReturnTo = Schema.Struct({ return_to: Schema.String });
const RawUser = Schema.Struct({
    id: Schema.optionalKey(Schema.String),
    common_name: Schema.optionalKey(Schema.NonEmptyString),
    email: Schema.optionalKey(Schema.String),
    name: Schema.optionalKey(Schema.String),
});
const Claims = RawUser.pipe(Schema.encodeKeys({ id: 'sub' }));
const UserJson = Schema.fromJsonString(Session.User);
const DevelopmentCookie = Schema.Struct({ [DEVELOPMENT.cookie]: UserJson });
const SignInForm = Schema.Struct({ email: Schema.NonEmptyString.pipe(Schema.decode(SchemaTransformation.trim())) });
const Provider = Schema.TaggedUnion({
    CloudflareAccess: { teamDomain: Origin, audience: Schema.NonEmptyString },
    ForwardAuth: { id: Header, email: Header, logout: Logout, name: Schema.optionalKey(Header) },
}).check(Schema.makeFilter((value) => value._tag !== 'ForwardAuth' || value.id !== value.email, { expected: 'distinct id and email header names' }));
const ProviderJson = Schema.fromJsonString(Provider);

// --- [SERVICES] ------------------------------------------------------------------------

class Identity extends Context.Service<Identity>()('@rasm/web-hosting/identity', {
    make: Effect.fnUntraced(function* (allowedEmails: readonly string[], options?: { readonly development?: boolean }) {
        const [configured, addresses] = yield* Effect.all([Config.option(Config.schema(ProviderJson, ENV.provider)), Config.schema(Addresses, ENV.allowed).pipe(Config.withDefault(allowedEmails))]);
        const normalized = new Set(addresses.map(String.toLowerCase));
        if (Option.isSome(configured)) {
            const { read, logout, redactedHeaders } = yield* Provider.match(configured.value, {
                CloudflareAccess: (cloudflare) => Effect.map(verifyCloudflare(cloudflare), (verify) => ({ read: verify, logout: CLOUDFLARE.logout, redactedHeaders: [CLOUDFLARE.header] as readonly string[] })),
                ForwardAuth: ({ id, email, name, logout: signOut }) =>
                    Effect.succeed({
                        read: HttpServerRequest.schemaHeaders(RawUser.pipe(Schema.encodeKeys({ id, email, ...(name === undefined ? {} : { name }) }))),
                        logout: signOut,
                        redactedHeaders: [id, email, ...(name === undefined ? [] : [name])] as readonly string[],
                    }),
            });
            const routes = Layer.mergeAll(
                HttpRouter.add('*', Session.paths.signIn, redirectBack),
                HttpRouter.add('*', Session.paths.signOut, Effect.as(guardSignOut, Security.clearSiteData(Security.noStore(HttpServerResponse.redirect(logout))))),
                Layer.succeed(Headers.CurrentRedactedNames, [...BASE_REDACTED_HEADERS, ...redactedHeaders]),
            );
            return { read: resolveUser(read.pipe(Effect.map(normalizeUser))), allowed: normalized, routes };
        }
        if (options?.development === true) {
            const readCookie = HttpServerRequest.schemaCookies(DevelopmentCookie).pipe(Effect.map(Struct.get(DEVELOPMENT.cookie)));
            const signInPage = yield* renderDevelopmentSignIn(addresses);
            const routes = Layer.mergeAll(
                HttpRouter.add('GET', Session.paths.signIn, Security.noStore(HttpServerResponse.text(signInPage, { contentType: 'text/html; charset=utf-8' }))),
                HttpRouter.add(
                    'POST',
                    Session.paths.signIn,
                    Effect.gen(function* () {
                        yield* Security.crossOriginProtection();
                        const form = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm).pipe(Effect.option);
                        if (Option.isNone(form)) {
                            return Security.noStore(HttpServerResponse.text(signInPage, { status: 400, contentType: 'text/html; charset=utf-8' }));
                        }
                        const { email } = form.value;
                        const encoded = yield* Effect.orDie(Schema.encodeEffect(UserJson)({ id: email, email: Option.some(email), name: Option.none() }));
                        const redirected = yield* redirectBack;
                        return yield* Effect.orDie(HttpServerResponse.setCookie(redirected, DEVELOPMENT.cookie, encoded, { path: '/', httpOnly: true, sameSite: 'lax' }));
                    }),
                ),
                HttpRouter.add(
                    '*',
                    Session.paths.signOut,
                    guardSignOut.pipe(
                        Effect.andThen(redirectBack),
                        Effect.flatMap((response) => Effect.orDie(HttpServerResponse.expireCookie(response, DEVELOPMENT.cookie, { path: '/' }))),
                        Effect.map(Security.clearSiteData),
                    ),
                ),
            );
            return { read: resolveUser(readCookie.pipe(Effect.asSome)), allowed: normalized, routes };
        }
        if (normalized.size > 0) {
            return yield* HostingError.of({ _tag: 'MissingAuthProvider' }, 'Identity')();
        }
        return { read: resolveUser(new Cause.NoSuchElementError()), allowed: normalized, routes: Layer.empty };
    }),
}) {
    static readonly variables = ENV;
    static readonly layer = (allowedEmails: readonly string[], options?: { readonly development?: boolean }) => Layer.effect(Identity, Identity.make(allowedEmails, options));
    static readonly routes = Layer.unwrap(Effect.map(Identity, Struct.get('routes')));
    static readonly user = Identity.use(({ read }) => read);
    static readonly session: Effect.Effect<typeof Session.Type, HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { read, allowed } = yield* Identity;
        return Option.match(yield* read, {
            onNone: (): typeof Session.Type => 'signedOut',
            onSome: ({ email }): typeof Session.Type => (Option.exists(email, (value) => allowed.has(String.toLowerCase(value))) ? 'allowed' : 'signedIn'),
        });
    }).pipe(Effect.withSpan('Identity.session'));
    static readonly requireSignedIn: Effect.Effect<typeof Session.User.Type, HttpApiError.Unauthorized | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { read } = yield* Identity;
        return yield* Effect.fromOption(yield* read, () => HttpApiError.Unauthorized.make());
    });
    static readonly requireAllowed: Effect.Effect<typeof Session.User.Type, HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { read, allowed } = yield* Identity;
        const user = yield* Effect.fromOption(yield* read, () => HttpApiError.Unauthorized.make());
        if (!Option.exists(user.email, (value) => allowed.has(String.toLowerCase(value)))) {
            return yield* HttpApiError.Forbidden.make();
        }
        return user;
    });
    static readonly requireSignedInLayer = Layer.effect(
        Session.RequireSignedIn,
        Effect.gen(function* () {
            const identity = yield* Identity;
            const resolve = Security.crossOriginProtection().pipe(Effect.andThen(Identity.requireSignedIn), Effect.provideService(Identity, identity));
            return (effect) => effect.pipe(Effect.provideServiceEffect(Session.CurrentUser, resolve), Effect.map(Security.noStore));
        }),
    );
    static readonly requireAllowedLayer = Layer.effect(
        Session.RequireAllowed,
        Effect.gen(function* () {
            const identity = yield* Identity;
            const resolve = Security.crossOriginProtection().pipe(Effect.andThen(Identity.requireAllowed), Effect.provideService(Identity, identity));
            return (effect) => effect.pipe(Effect.provideServiceEffect(Session.CurrentUser, resolve), Effect.map(Security.noStore));
        }),
    );
    static readonly encodeEnv = Effect.fnUntraced(function* (provider: typeof Provider.Encoded, allowedEmails?: readonly string[]) {
        const decoded = yield* Schema.decodeEffect(Provider)(provider);
        const serialized = yield* Schema.encodeEffect(ProviderJson)(decoded);
        if (allowedEmails === undefined) {
            return { [ENV.provider]: serialized };
        }
        const encodedAllowed = yield* Schema.encodeEffect(Addresses)(allowedEmails);
        return { [ENV.provider]: serialized, [ENV.allowed]: encodedAllowed };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderDevelopmentSignIn = (allowedEmails: readonly string[]) => {
    const options = Effect.forEach(allowedEmails, (email) => Template.make`<option value="${email}"></option>`);
    return Template.make`<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Sign in</title><form method="post"><label>Email <input autocomplete="email" autofocus list="allowed-emails" name="email" required type="email"></label><datalist id="allowed-emails">${options}</datalist> <button>Sign in</button></form>`;
};
const guardSignOut = Effect.gen(function* () {
    const request = yield* HttpServerRequest.HttpServerRequest;
    if (request.method !== 'GET' && request.method !== 'HEAD') {
        return yield* Security.crossOriginProtection();
    }
    const site = request.headers['sec-fetch-site'];
    if (site !== undefined && site !== 'same-origin' && site !== 'none') {
        return yield* HttpApiError.Forbidden.make();
    }
});
const redirectBack = HttpServerRequest.schemaSearchParams(ReturnTo).pipe(
    Effect.option,
    Effect.map(
        Function.flow(
            Option.flatMapNullishOr(({ return_to }) => URL.parse(return_to, LOCAL_ORIGIN)),
            Option.filter(({ origin, pathname }) => origin === LOCAL_ORIGIN && !pathname.startsWith('//')),
            Option.match({ onNone: () => '/', onSome: ({ pathname, search, hash }) => `${pathname}${search}${hash}` }),
            HttpServerResponse.redirect,
            Security.noStore,
        ),
    ),
);
const normalizeUser = (raw: typeof RawUser.Type): Option.Option<typeof Session.User.Type> => {
    const id = raw.id !== undefined && String.isNonEmpty(raw.id) ? raw.id : raw.common_name;
    if (id === undefined) {
        return Option.none();
    }
    return Option.some({
        id,
        email: Option.fromUndefinedOr(raw.email).pipe(Option.filter(String.isNonEmpty)),
        name: Option.fromUndefinedOr(raw.name).pipe(Option.filter(String.isNonEmpty)),
    });
};
const readCloudflareToken = ({ headers, cookies }: HttpServerRequest.HttpServerRequest) =>
    Headers.get(headers, CLOUDFLARE.header).pipe(
        Option.orElse(() => Record.get(cookies, CLOUDFLARE.cookie)),
        Option.filter((value) => value.length <= CLOUDFLARE.maxTokenLength),
        Effect.fromOption,
    );
const verifyCloudflare = ({ teamDomain, audience }: typeof Provider.cases.CloudflareAccess.Type) =>
    Effect.all([HttpClient.HttpClient, Signature.Signature]).pipe(
        Effect.flatMap(([client, signature]) =>
            Jwks.makeRemote({ url: new URL(CLOUDFLARE.certs, teamDomain).href }).pipe(
                Effect.provideService(HttpClient.HttpClient, client),
                Effect.provideService(FetchHttpClient.RequestInit, { redirect: 'manual' }),
                Effect.map((jwks) =>
                    HttpServerRequest.HttpServerRequest.pipe(
                        Effect.flatMap(readCloudflareToken),
                        Effect.flatMap((token) => Jwt.verifyWithKeySet(Claims, token, { issuer: teamDomain.origin, audience, algorithms: [CLOUDFLARE.algorithm], requiredClaims: ['exp'], clockTolerance: CLOUDFLARE.clockTolerance })),
                        Effect.map(Struct.get('claims')),
                        Effect.provideService(Jwks.Jwks, jwks),
                        Effect.provideService(Signature.Signature, signature),
                    ),
                ),
            ),
        ),
    );
const resolveUser = (read: Effect.Effect<Option.Option<typeof Session.User.Type>, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
    read.pipe(
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], () => Effect.succeedNone),
        Effect.catchReason('JoseError', 'KeySetUnavailable', Effect.fail, () => Effect.succeedNone),
        Effect.tapError(Effect.logError),
        Effect.mapError(() => HttpApiError.ServiceUnavailable.make()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Identity };
