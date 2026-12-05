import { Cause, Config, Context, Effect, Function, Layer, Option, Predicate, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { SecureRandom, Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpMethod, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { Jwks, type JoseError, Jwt } from 'effect/jose';
import { Session } from '#/session';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOUDFLARE = { header: 'cf-access-jwt-assertion', cookie: 'CF_Authorization', algorithm: 'RS256', certs: '/cdn-cgi/access/certs', logout: '/cdn-cgi/access/logout', maxTokenLength: 16_384 } as const;
const DEVELOPMENT = { cookie: 'development-user', page: '<!doctype html><title>Sign in</title><form method="post"><label>Email <input autofocus name="email" required type="email"></label> <button>Sign in</button></form>' } as const;
const ENV = { access: 'ACCESS', allowed: 'ALLOWED' } as const;
const LOCAL_ORIGIN = 'https://local.invalid';
const SCHEME_PREFIX = /^[a-z][a-z\d+.-]*:/iu;
const noStore = HttpServerResponse.setHeader('Cache-Control', 'private, no-store');
const sameOrigin = Effect.filterOrFail(
    HttpServerRequest.HttpServerRequest,
    ({ method, headers }) => !HttpMethod.hasBody(method) || headers['sec-fetch-site'] === 'same-origin',
    () => HttpApiError.Forbidden.make(),
);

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
const User = Schema.Struct({ id: Schema.NonEmptyString, email: Schema.OptionFromOptionalKey(Schema.String) });
const Claims = User.pipe(Schema.encodeKeys({ id: 'sub' }));
const UserJson = Schema.fromJsonString(User);
const DevelopmentCookie = Schema.Struct({ [DEVELOPMENT.cookie]: UserJson });
const SignInForm = Schema.Struct({ email: Schema.NonEmptyString });
const Access = Schema.TaggedUnion({
    Cloudflare: { teamDomain: Origin, audience: Schema.NonEmptyString },
    Forwarded: { id: Header, email: Header, logout: Logout },
}).check(Schema.makeFilter((value) => value._tag !== 'Forwarded' || value.id !== value.email, { expected: 'distinct id and email header names' }));
const AccessJson = Schema.fromJsonString(Access);

// --- [SERVICES] ------------------------------------------------------------------------

class Identity extends Context.Service<Identity>()('@rasm/web-hosting/identity', {
    make: Effect.fnUntraced(function* (allowed: readonly string[]) {
        const [configured, addresses] = yield* Effect.all([Config.option(Config.schema(AccessJson, ENV.access)), Config.schema(Addresses, ENV.allowed).pipe(Config.withDefault(allowed))]);
        const normalized = new Set(addresses.map(String.toLowerCase));
        if (Option.isSome(configured)) {
            const { read, logout } = yield* Access.match(configured.value, {
                Cloudflare: (cloudflare) => Effect.map(verifyCloudflare(cloudflare), (verify) => ({ read: verify, logout: CLOUDFLARE.logout })),
                Forwarded: ({ id, email, logout: signOut }) => Effect.succeed({ read: User.pipe(Schema.encodeKeys({ id, email }), HttpServerRequest.schemaHeaders), logout: signOut }),
            });
            const routes = Layer.mergeAll(HttpRouter.add('*', Session.paths.signin, redirectBack), HttpRouter.add('*', Session.paths.signout, noStore(HttpServerResponse.redirect(logout))));
            return { read: resolveUser(read), allowed: normalized, routes };
        }
        if (Predicate.hasProperty(import.meta.env, 'DEV') && Object.is(import.meta.env.DEV, true)) {
            const readCookie = HttpServerRequest.schemaCookies(DevelopmentCookie).pipe(Effect.map(Struct.get(DEVELOPMENT.cookie)));
            const routes = Layer.mergeAll(
                HttpRouter.add('GET', Session.paths.signin, noStore(HttpServerResponse.html(DEVELOPMENT.page))),
                HttpRouter.add(
                    'POST',
                    Session.paths.signin,
                    Effect.gen(function* () {
                        yield* sameOrigin;
                        const { email } = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm);
                        const encoded = yield* Effect.orDie(Schema.encodeEffect(UserJson)({ id: email, email: Option.some(email) }));
                        return HttpServerResponse.setCookieUnsafe(yield* redirectBack, DEVELOPMENT.cookie, encoded, { path: '/', httpOnly: true, sameSite: 'lax' });
                    }),
                ),
                HttpRouter.add('*', Session.paths.signout, Effect.map(redirectBack, HttpServerResponse.expireCookieUnsafe(DEVELOPMENT.cookie, { path: '/' }))),
            );
            return { read: resolveUser(readCookie), allowed: normalized, routes };
        }
        return { read: resolveUser(new Cause.NoSuchElementError()), allowed: normalized, routes: Layer.empty };
    }),
}) {
    static readonly variables = ENV;
    static readonly sameOrigin = sameOrigin;
    static readonly noStore = noStore;
    static readonly layer = (allowed: readonly string[]) => Layer.effect(Identity, Identity.make(allowed));
    static readonly routes = Layer.unwrap(Effect.map(Identity, Struct.get('routes')));
    static readonly user = Identity.use(({ read }) => read);
    static readonly session: Effect.Effect<typeof Session.Type, HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Effect.gen(function* () {
        const { read, allowed } = yield* Identity;
        return Option.match(yield* read, {
            onNone: (): typeof Session.Type => 'signedOut',
            onSome: ({ email }): typeof Session.Type => (Option.exists(email, (value) => allowed.has(String.toLowerCase(value))) ? 'allowed' : 'signedIn'),
        });
    }).pipe(Effect.withSpan('Identity.session'));
    static readonly env = Effect.fnUntraced(function* (access: typeof Access.Encoded, allowed?: readonly string[]) {
        const decoded = yield* Schema.decodeEffect(Access)(access);
        const serialized = yield* Schema.encodeEffect(AccessJson)(decoded);
        if (allowed === undefined) {
            return { [ENV.access]: serialized };
        }
        const encodedAllowed = yield* Schema.encodeEffect(Addresses)(allowed);
        return { [ENV.access]: serialized, [ENV.allowed]: encodedAllowed };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const redirectBack = HttpServerRequest.schemaSearchParams(Session.ReturnTo).pipe(
    Effect.option,
    Effect.map(
        Function.flow(
            Option.flatMapNullishOr(({ return_to }) => URL.parse(return_to, LOCAL_ORIGIN)),
            Option.filter(({ origin, pathname }) => origin === LOCAL_ORIGIN && !pathname.startsWith('//')),
            Option.match({ onNone: () => '/', onSome: ({ pathname, search, hash }) => `${pathname}${search}${hash}` }),
            HttpServerResponse.redirect,
            noStore,
        ),
    ),
);
const verifyCloudflare = ({ teamDomain, audience }: typeof Access.cases.Cloudflare.Type) =>
    Effect.map(
        Layer.build(Layer.mergeAll(Jwks.layerRemote({ url: new URL(CLOUDFLARE.certs, teamDomain).href }).pipe(Layer.provide(FetchHttpClient.layer.pipe(Layer.provide(Layer.succeed(FetchHttpClient.RequestInit, { redirect: 'manual' }))))), Signature.layerWebCrypto.pipe(Layer.provide(SecureRandom.layerWebCrypto)))),
        (keys) =>
            HttpServerRequest.HttpServerRequest.pipe(
                Effect.flatMap(({ headers, cookies }) =>
                    Headers.get(headers, CLOUDFLARE.header).pipe(
                        Option.orElse(() => Record.get(cookies, CLOUDFLARE.cookie)),
                        Option.filter((value) => value.length <= CLOUDFLARE.maxTokenLength),
                        Effect.fromOption,
                    ),
                ),
                Effect.flatMap((token) => Jwt.verifyWithKeySet(Claims, token, { issuer: teamDomain.origin, audience, algorithms: [CLOUDFLARE.algorithm], requiredClaims: ['exp'] })),
                Effect.map(Struct.get('claims')),
                Effect.provideContext(keys),
            ),
    );
const resolveUser = (read: Effect.Effect<typeof User.Type, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
    read.pipe(
        Effect.map(({ id, email }) => Option.some({ id, email: Option.filter(email, String.isNonEmpty) })),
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
