import { Array, Cause, Config, Context, Duration, Effect, Function, Layer, Option, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { Jwks, type JoseError, Jwt } from 'effect/jose';
import { HostingError } from '#/error';
import { Security } from '#/security';
import { Session } from '#/session';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOUDFLARE = { header: 'cf-access-jwt-assertion', cookie: 'CF_Authorization', algorithm: 'RS256', certs: '/cdn-cgi/access/certs', logout: '/cdn-cgi/access/logout', maxTokenLength: 16_384, clockTolerance: Duration.seconds(30) } as const;
const DEVELOPMENT_COOKIE = 'development-user';
const ENV = { provider: 'ACCESS', allowed: 'ALLOWED' } as const;
const LOCAL_ORIGIN = 'https://local.invalid';
const SCHEME_PREFIX = /^[a-z][a-z\d+.-]*:/iu;
const HTML_ESCAPE: Record.ReadonlyRecord<string, string> = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' };

// --- [MODELS] --------------------------------------------------------------------------

const hasUnsafePathChar = (value: string): boolean =>
    value.includes('\\') ||
    [...value].some((character) => {
        const code = character.codePointAt(0) ?? 0;
        return code <= 0x1f || code === 0x7f;
    });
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
            if (hasUnsafePathChar(value)) {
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
    Schema.makeFilter(
        (value) => {
            if (value._tag !== 'ForwardAuth') {
                return true;
            }
            const names = [value.id, value.email, ...(value.name === undefined ? [] : [value.name])];
            return new Set(names).size === names.length;
        },
        { expected: 'distinct ForwardAuth header names' },
    ),
);
const ProviderJson = Schema.fromJsonString(Provider);

// --- [SERVICES] ------------------------------------------------------------------------

class Identity extends Context.Service<Identity>()('@rasm/web-hosting/identity', {
    make: Effect.fnUntraced(function* (allowedEmails: readonly string[], options?: { readonly development?: boolean }) {
        const [configured, addresses] = yield* Effect.all([Config.option(Config.schema(ProviderJson, ENV.provider)), Config.schema(Addresses, ENV.allowed).pipe(Config.withDefault(allowedEmails))]);
        const normalized = new Set(addresses.map(String.toLowerCase));
        if (Option.isSome(configured)) {
            const { read, logout, redactedHeaders } = yield* Provider.match(configured.value, {
                CloudflareAccess: (cloudflare) => Effect.map(verifyCloudflare(cloudflare), (verify) => ({ read: verify, logout: CLOUDFLARE.logout, redactedHeaders: [CLOUDFLARE.header] as readonly string[] })),
                ForwardAuth: ({ id, email, name, logout: signOut }) => {
                    const readForwardAuth =
                        name === undefined
                            ? HttpServerRequest.schemaHeaders(
                                  Schema.Struct({
                                      id: Schema.optionalKey(Schema.String),
                                      email: Schema.optionalKey(Schema.String),
                                  }).pipe(Schema.encodeKeys({ id, email })),
                              ).pipe(Effect.map(normalizeUser))
                            : HttpServerRequest.schemaHeaders(
                                  Schema.Struct({
                                      id: Schema.optionalKey(Schema.String),
                                      email: Schema.optionalKey(Schema.String),
                                      name: Schema.optionalKey(Schema.String),
                                  }).pipe(Schema.encodeKeys({ id, email, name })),
                              ).pipe(Effect.map(normalizeUser));
                    return Effect.succeed({
                        read: readForwardAuth,
                        logout: signOut,
                        redactedHeaders: [id, email, ...(name === undefined ? [] : [name])] as readonly string[],
                    });
                },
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
            return { read: resolveUser(read), allowed: normalized, routes };
        }
        if (options?.development === true) {
            const readCookie = HttpServerRequest.schemaCookies(DevelopmentCookie).pipe(Effect.map(Struct.get(DEVELOPMENT_COOKIE)));
            const signInPage = renderDevelopmentSignIn(addresses);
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
                        const form = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm).pipe(
                            Effect.asSome,
                            Effect.catchTag('SchemaError', () => Effect.succeedNone),
                        );
                        if (Option.isNone(form)) {
                            return Security.noStore(HttpServerResponse.text(signInPage, { status: HttpStatus.fromLiteral('BadRequest'), contentType: 'text/html; charset=utf-8' }));
                        }
                        const { email } = form.value;
                        const encoded = yield* Effect.orDie(Schema.encodeEffect(UserJson)({ id: email, email: Option.some(email), name: Option.none() }));
                        const redirected = yield* redirectBack;
                        return HttpServerResponse.setCookieUnsafe(redirected, DEVELOPMENT_COOKIE, encoded, { path: '/', httpOnly: true, sameSite: 'lax' });
                    }),
                ),
                HttpRouter.add('GET', Session.paths.signOut, signOutHandler),
                HttpRouter.add('POST', Session.paths.signOut, signOutHandler),
            );
            return { read: resolveUser(readCookie.pipe(Effect.asSome)), allowed: normalized, routes };
        }
        if (normalized.size > 0) {
            return yield* HostingError.of({ _tag: 'MissingAuthProvider' }, 'Identity')();
        }
        return { read: resolveUser(new Cause.NoSuchElementError()), allowed: normalized, routes: Layer.empty };
    }),
}) {
    // --- [DESCRIPTORS]

    static readonly variables = ENV;

    // --- [LAYERS]

    static readonly layer = (allowedEmails: readonly string[], options?: { readonly development?: boolean }) => Layer.effect(Identity, Identity.make(allowedEmails, options));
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
    static readonly requireSignedIn: Effect.Effect<typeof Session.User.Type, HttpApiError.Unauthorized | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { read } = yield* Identity;
        const current = yield* read;
        return yield* Effect.fromOption(current, () => HttpApiError.Unauthorized.make());
    });
    static readonly requireAllowed: Effect.Effect<typeof Session.User.Type, HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { read, allowed } = yield* Identity;
        const current = yield* read;
        const user = yield* Effect.fromOption(current, () => HttpApiError.Unauthorized.make());
        if (!isAllowed(allowed, user)) {
            return yield* HttpApiError.Forbidden.make();
        }
        return user;
    });

    // --- [MIDDLEWARE]

    static readonly #middleware = <E extends HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable>(requirement: Effect.Effect<typeof Session.User.Type, E, Identity | HttpServerRequest.HttpServerRequest>) =>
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

const isAllowed = (allowed: ReadonlySet<string>, user: typeof Session.User.Type): boolean => Option.exists(user.email, (value) => allowed.has(String.toLowerCase(value)));
const escapeHtml = (value: string): string => value.replaceAll(/[&<>"']/gu, (character) => HTML_ESCAPE[character] ?? character);
const renderDevelopmentSignIn = (allowedEmails: readonly string[]): string => {
    const options = allowedEmails.map((email) => `<option value="${escapeHtml(email)}"></option>`).join('');
    return `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Sign in</title><form method="post"><label>Email <input autocomplete="email" autofocus list="allowed-emails" name="email" required type="email"></label><datalist id="allowed-emails">${options}</datalist> <button>Sign in</button></form>`;
};
const guardSignOut = Effect.gen(function* () {
    const request = yield* HttpServerRequest.HttpServerRequest;
    if (request.method === 'HEAD') {
        return yield* HttpApiError.Forbidden.make();
    }
    if (request.method !== 'GET') {
        return yield* Security.crossOriginProtection();
    }
    const site = request.headers['sec-fetch-site'];
    if (site !== undefined && site !== 'same-origin' && site !== 'none') {
        return yield* HttpApiError.Forbidden.make();
    }
});
const redirectBack = HttpServerRequest.schemaSearchParams(Session.ReturnTo).pipe(
    Effect.option,
    Effect.map(
        Function.flow(
            Option.filter(({ return_to }) => !hasUnsafePathChar(return_to)),
            Option.flatMapNullishOr(({ return_to }) => URL.parse(return_to, LOCAL_ORIGIN)),
            Option.filter(({ origin, pathname }) => origin === LOCAL_ORIGIN && !pathname.startsWith('//')),
            Option.match({ onNone: () => '/', onSome: ({ pathname, search, hash }) => `${pathname}${search}${hash}` }),
            HttpServerResponse.redirect,
            Security.noStore,
        ),
    ),
);
const normalizeUser = (raw: { readonly id?: string; readonly common_name?: string; readonly email?: string; readonly name?: string }): Option.Option<typeof Session.User.Type> => {
    const fallbackId = raw.common_name !== undefined && String.isNonEmpty(raw.common_name) ? raw.common_name : undefined;
    const id = raw.id !== undefined && String.isNonEmpty(raw.id) ? raw.id : fallbackId;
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
        Effect.flatMap(([client, signature]) => {
            const noRedirectClient = HttpClient.transformResponse(client, Effect.provideService(FetchHttpClient.RequestInit, { redirect: 'manual' }));
            return Jwks.makeRemote({ url: new URL(CLOUDFLARE.certs, teamDomain).href }).pipe(
                Effect.provideService(HttpClient.HttpClient, noRedirectClient),
                Effect.map((jwks) =>
                    HttpServerRequest.HttpServerRequest.pipe(
                        Effect.flatMap(readCloudflareToken),
                        Effect.flatMap((token) => Jwt.verifyWithKeySet(CloudflareClaims, token, { issuer: teamDomain.origin, audience, algorithms: [CLOUDFLARE.algorithm], requiredClaims: ['exp'], clockTolerance: CLOUDFLARE.clockTolerance })),
                        Effect.map(({ claims }) =>
                            normalizeUser({
                                ...(claims.sub === undefined ? {} : { id: claims.sub }),
                                ...(claims.common_name === undefined ? {} : { common_name: claims.common_name }),
                                ...(claims.email === undefined ? {} : { email: claims.email }),
                                ...(claims.name === undefined ? {} : { name: claims.name }),
                            }),
                        ),
                        Effect.provideService(Jwks.Jwks, jwks),
                        Effect.provideService(Signature.Signature, signature),
                    ),
                ),
            );
        }),
    );
const resolveUser = (read: Effect.Effect<Option.Option<typeof Session.User.Type>, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
    read.pipe(
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], () => Effect.succeedNone),
        Effect.catchReasons('JoseError', {
            InvalidToken: () => Effect.succeedNone,
            AlgorithmNotAllowed: () => Effect.succeedNone,
            SignatureVerificationFailed: () => Effect.succeedNone,
            DecryptionFailed: () => Effect.succeedNone,
            KeyNotFound: () => Effect.succeedNone,
            ClaimValidationFailed: () => Effect.succeedNone,
        }),
        Effect.tapError(Effect.logError),
        Effect.mapError(() => HttpApiError.ServiceUnavailable.make()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Identity };
