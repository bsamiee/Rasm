import { Array, Cause, Config, Context, Duration, Effect, Function, Layer, Match, Option, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { Jwks, type JoseError, Jwt } from 'effect/jose';
import { escapeAttribute } from 'entities/escape';
import { Session } from '#/auth/session';
import { HostingError } from '#/error';
import { Security } from '#/http/security';

// --- [TYPES] ---------------------------------------------------------------------------

type User = typeof Session.User.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOUDFLARE = { header: 'cf-access-jwt-assertion', cookie: 'CF_Authorization', algorithm: 'RS256', certs: '/cdn-cgi/access/certs', logout: '/cdn-cgi/access/logout', maxTokenLength: 16_384, clockTolerance: Duration.seconds(30) } as const;
const DEVELOPMENT_COOKIE = 'development-user';
const ENV = { provider: 'ACCESS', allowed: 'ALLOWED' } as const;
const LOCAL_ORIGIN = 'https://local.invalid';
const SCHEME_PREFIX = /^[a-z][a-z\d+.-]*:/iu;
const UNSAFE_PATH_CHAR = /[\\\p{Cc}]/u;

// --- [MODELS] --------------------------------------------------------------------------

const Header = Schema.NonEmptyString.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const Origin = Schema.NonEmptyString.pipe(
    Schema.decodeTo(Schema.URLFromString.check(Schema.makeFilter(({ href, origin, protocol }) => protocol === 'https:' && href === `${origin}/`, { expected: 'HTTPS origin or its host' })), {
        decode: SchemaGetter.transform((stated: string) => (SCHEME_PREFIX.test(stated) ? stated : `https://${stated}`)),
        encode: SchemaGetter.passthrough(),
    }),
);
const Logout = Schema.NonEmptyString.check(
    Schema.makeFilter(
        (value) => {
            if (UNSAFE_PATH_CHAR.test(value)) {
                return false;
            }
            if (value.startsWith('/')) {
                return !value.startsWith('//') && URL.parse(value, LOCAL_ORIGIN)?.origin === LOCAL_ORIGIN;
            }
            return URL.parse(value)?.protocol === 'https:';
        },
        { expected: 'relative path or HTTPS URL' },
    ),
);
const Addresses = Schema.NonEmptyString.pipe(Schema.Array, Schema.fromJsonString);
const CloudflareClaims = Schema.Struct({
    sub: Schema.optionalKey(Schema.String),
    common_name: Schema.optionalKey(Schema.String),
    email: Schema.optionalKey(Schema.String),
    name: Schema.optionalKey(Schema.String),
});
const UserJson = Schema.fromJsonString(Session.User);
const DevelopmentCookie = Schema.Struct({ [DEVELOPMENT_COOKIE]: UserJson });
const SignInForm = Schema.Struct({ email: Schema.Trim.check(Schema.isNonEmpty()) });
const Provider = Schema.TaggedUnion({
    CloudflareAccess: { teamDomain: Origin, audience: Schema.NonEmptyString },
    ForwardAuth: { id: Header, email: Header, logout: Logout, name: Schema.optionalKey(Header) },
}).check(
    Schema.makeFilter((value) => value._tag !== 'ForwardAuth' || (value.id !== value.email && value.name !== value.id && value.name !== value.email), {
        expected: 'distinct ForwardAuth header names',
    }),
);
const ProviderJson = Schema.fromJsonString(Provider);

// --- [SERVICES] ------------------------------------------------------------------------

class Identity extends Context.Service<Identity>()('@rasm/web-hosting/auth/identity', {
    make: Effect.fnUntraced(function* (allowedEmails: readonly string[] = [], options?: { readonly development?: boolean }) {
        const [configured, addresses] = yield* Effect.all([Config.option(Config.schema(ProviderJson, ENV.provider)), Config.schema(Addresses, ENV.allowed).pipe(Config.withDefault(allowedEmails))]);
        const allowed = new Set(addresses.map(String.toLowerCase));
        if (Option.isSome(configured)) {
            const { read, logout, redactedHeaders } = yield* Provider.match(configured.value, {
                CloudflareAccess: verifyCloudflare,
                ForwardAuth: ({ id, email, name, logout: signOut }) =>
                    Effect.succeed({
                        read: Effect.map(HttpServerRequest.HttpServerRequest, ({ headers }) => normalizeUser({ id: headers[id], email: headers[email], name: name === undefined ? undefined : headers[name] })),
                        logout: signOut,
                        redactedHeaders: [id, email, ...(name === undefined ? [] : [name])],
                    }),
            });
            const signOutHandler = Effect.as(guardSignOut, Security.clearSiteData(Security.noStore(HttpServerResponse.redirect(logout))));
            const routes = Layer.mergeAll(
                HttpRouter.add('GET', Session.paths.signIn, redirectBack),
                HttpRouter.add('GET', Session.paths.signOut, signOutHandler),
                HttpRouter.add('POST', Session.paths.signOut, signOutHandler),
                Layer.effect(
                    Headers.CurrentRedactedNames,
                    Effect.map(Headers.CurrentRedactedNames, (existing) => Array.dedupe([...existing, ...redactedHeaders])),
                ),
            );
            return { read: resolveUser(read), allowed, routes };
        }
        if (options?.development === true) {
            const readCookie = HttpServerRequest.schemaCookies(DevelopmentCookie).pipe(Effect.map(Struct.get(DEVELOPMENT_COOKIE)));
            const emailOptions = addresses.map((email) => `<option value="${escapeAttribute(email)}"></option>`).join('');
            const signInPage = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Sign in</title><form method="post"><label>Email <input autocomplete="email" autofocus list="allowed-emails" name="email" required type="email"></label><datalist id="allowed-emails">${emailOptions}</datalist> <button>Sign in</button></form>`;
            const signOutHandler = guardSignOut.pipe(
                Effect.andThen(redirectBack),
                Effect.map((response) => Security.clearSiteData(HttpServerResponse.expireCookieUnsafe(response, DEVELOPMENT_COOKIE, { path: '/' }))),
            );
            const routes = Layer.mergeAll(
                HttpRouter.add('GET', Session.paths.signIn, Security.noStore(HttpServerResponse.text(signInPage, { contentType: 'text/html; charset=utf-8' }))),
                HttpRouter.add(
                    'POST',
                    Session.paths.signIn,
                    Effect.gen(function* () {
                        yield* Security.crossOriginProtection();
                        const { email } = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm);
                        const encoded = yield* Effect.orDie(Schema.encodeEffect(UserJson)({ id: email, email: Option.some(email), name: Option.none() }));
                        const redirected = yield* redirectBack;
                        return HttpServerResponse.setCookieUnsafe(redirected, DEVELOPMENT_COOKIE, encoded, { path: '/', httpOnly: true, sameSite: 'lax' });
                    }).pipe(Effect.catchTag('SchemaError', () => Effect.succeed(Security.noStore(HttpServerResponse.text(signInPage, { status: HttpStatus.fromLiteral('BadRequest'), contentType: 'text/html; charset=utf-8' }))))),
                ),
                HttpRouter.add('GET', Session.paths.signOut, signOutHandler),
                HttpRouter.add('POST', Session.paths.signOut, signOutHandler),
            );
            return { read: resolveUser(readCookie.pipe(Effect.asSome)), allowed, routes };
        }
        if (allowed.size > 0) {
            return yield* HostingError.of({ _tag: 'MissingAuthProvider' }, 'Identity')();
        }
        return { read: resolveUser(new Cause.NoSuchElementError()), allowed, routes: Layer.empty };
    }),
}) {
    // --- [DESCRIPTORS]

    static readonly variables = ENV;
    static readonly Provider = Provider;

    // --- [LAYERS]

    static readonly layer = (allowedEmails: readonly string[] = [], options?: { readonly development?: boolean }) => Layer.effect(Identity, Identity.make(allowedEmails, options));
    static readonly routes = Layer.unwrap(Effect.map(Identity, Struct.get('routes')));

    // --- [READERS]

    static readonly user = Identity.use(({ read }) => read);
    static readonly session: Effect.Effect<Session, HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { read, allowed } = yield* Identity;
        const current = yield* read;
        return Option.match(current, {
            onNone: (): Session => 'signedOut',
            onSome: (user): Session => (isAllowed(allowed, user) ? 'allowed' : 'signedIn'),
        });
    }).pipe(Effect.withSpan('Identity.session'));
    static readonly requireSignedIn: Effect.Effect<User, HttpApiError.Unauthorized | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.user.pipe(Effect.flatMap((current) => Effect.fromOption(current, () => HttpApiError.Unauthorized.make())));
    static readonly requireAllowed: Effect.Effect<User, HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { allowed } = yield* Identity;
        const user = yield* Identity.requireSignedIn;
        return isAllowed(allowed, user) ? user : yield* HttpApiError.Forbidden.make();
    });

    // --- [MIDDLEWARE]

    static readonly #middleware = <E extends HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable>(requirement: Effect.Effect<User, E, Identity | HttpServerRequest.HttpServerRequest>) =>
        Effect.map(Identity, (identity) => {
            const resolve = Security.crossOriginProtection().pipe(Effect.andThen(requirement), Effect.provideService(Identity, identity));
            return <A, E2, R>(effect: Effect.Effect<A, E2, R>) =>
                effect.pipe(
                    Effect.provideServiceEffect(Session.CurrentUser, resolve),
                    HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(Security.noStore(response))),
                );
        });
    static readonly requireSignedInLayer = Layer.effect(Session.RequireSignedIn, Identity.#middleware(Identity.requireSignedIn));
    static readonly requireAllowedLayer = Layer.effect(Session.RequireAllowed, Identity.#middleware(Identity.requireAllowed));

    // --- [ENCODING]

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

const isAllowed = (allowed: ReadonlySet<string>, user: User): boolean => Option.exists(user.email, (value) => allowed.has(String.toLowerCase(value)));
const guardSignOut = Effect.flatMap(HttpServerRequest.HttpServerRequest, ({ method, headers }) =>
    Match.value({ method, site: headers['sec-fetch-site'] }).pipe(
        Match.whenOr({ method: 'GET', site: undefined }, { method: 'GET', site: 'same-origin' }, { method: 'GET', site: 'none' }, () => Effect.void),
        Match.whenOr({ method: 'GET' }, { method: 'HEAD' }, () => HttpApiError.Forbidden.make()),
        Match.orElse(() => Security.crossOriginProtection()),
    ),
);
const redirectBack = HttpServerRequest.schemaSearchParams(Session.ReturnTo).pipe(
    Effect.option,
    Effect.map(
        Function.flow(
            Option.filter(({ return_to }) => !UNSAFE_PATH_CHAR.test(return_to)),
            Option.flatMapNullishOr(({ return_to }) => URL.parse(return_to, LOCAL_ORIGIN)),
            Option.filter(({ origin, pathname }) => origin === LOCAL_ORIGIN && !pathname.startsWith('//')),
            Option.match({ onNone: () => '/', onSome: ({ pathname, search, hash }) => `${pathname}${search}${hash}` }),
            HttpServerResponse.redirect,
            Security.noStore,
        ),
    ),
);
const normalizeUser = (raw: { readonly id?: string | undefined; readonly sub?: string | undefined; readonly common_name?: string | undefined; readonly email?: string | undefined; readonly name?: string | undefined }): Option.Option<User> =>
    Array.findFirst([raw.id, raw.sub, raw.common_name], Schema.is(Schema.NonEmptyString)).pipe(
        Option.map((id) => ({
            id,
            email: Option.fromUndefinedOr(raw.email).pipe(Option.filter(String.isNonEmpty)),
            name: Option.fromUndefinedOr(raw.name).pipe(Option.filter(String.isNonEmpty)),
        })),
    );
const verifyCloudflare = Effect.fnUntraced(function* ({ teamDomain, audience }: typeof Provider.cases.CloudflareAccess.Type) {
    const [client, signature] = yield* Effect.all([HttpClient.HttpClient, Signature.Signature]);
    const noRedirectClient = HttpClient.transformResponse(client, Effect.provideService(FetchHttpClient.RequestInit, { redirect: 'manual' }));
    const jwks = yield* Jwks.makeRemote({ url: new URL(CLOUDFLARE.certs, teamDomain).href }).pipe(Effect.provideService(HttpClient.HttpClient, noRedirectClient));
    const read = Effect.gen(function* () {
        const { headers, cookies } = yield* HttpServerRequest.HttpServerRequest;
        const token = yield* Headers.get(headers, CLOUDFLARE.header).pipe(
            Option.orElse(() => Record.get(cookies, CLOUDFLARE.cookie)),
            Option.filter((value) => value.length <= CLOUDFLARE.maxTokenLength),
            Effect.fromOption,
        );
        const { claims } = yield* Jwt.verifyWithKeySet(CloudflareClaims, token, { issuer: teamDomain.origin, audience, algorithms: [CLOUDFLARE.algorithm], requiredClaims: ['exp'], clockTolerance: CLOUDFLARE.clockTolerance });
        return normalizeUser(claims);
    }).pipe(Effect.provideService(Jwks.Jwks, jwks), Effect.provideService(Signature.Signature, signature));
    return { read, logout: CLOUDFLARE.logout, redactedHeaders: [CLOUDFLARE.header] };
});
const resolveUser = (read: Effect.Effect<Option.Option<User>, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
    read.pipe(
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], () => Effect.succeedNone),
        Effect.catchReasons('JoseError', {
            InvalidToken: () => Effect.succeedNone,
            AlgorithmNotAllowed: () => Effect.succeedNone,
            SignatureVerificationFailed: () => Effect.succeedNone,
            KeyNotFound: () => Effect.succeedNone,
            AmbiguousKey: () => Effect.succeedNone,
            ClaimValidationFailed: () => Effect.succeedNone,
        }),
        Effect.tapError(Effect.logError),
        Effect.mapError(() => HttpApiError.ServiceUnavailable.make()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Identity };
