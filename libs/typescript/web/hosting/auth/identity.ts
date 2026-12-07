import { Array, type Cause, Config, Context, Duration, Effect, Function, Layer, Match, Option, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { Jwks, type JoseError, Jwt } from 'effect/jose';
import { Head } from 'effect/ui';
import { Html, HtmlHead, HtmlServer } from 'effect/ui/html';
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
            return value.startsWith('/') ? !value.startsWith('//') && URL.parse(value, LOCAL_ORIGIN)?.origin === LOCAL_ORIGIN : URL.parse(value)?.protocol === 'https:';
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
            return { read: resolveUser(read), allowed, routes: providerRoutes(logout, redactedHeaders) };
        }
        if (options?.development === true) {
            return { ...developmentMode(addresses), allowed };
        }
        if (allowed.size > 0) {
            return yield* HostingError.of({ _tag: 'MissingAuthProvider' }, 'Identity')();
        }
        return { read: noUser, allowed, routes: Layer.empty };
    }),
}) {
    // --- [DESCRIPTORS]

    static readonly variables = ENV;
    static readonly Provider = Provider;

    // --- [LAYERS]

    static readonly layer = (allowedEmails: readonly string[] = [], options?: { readonly development?: boolean }) => Layer.effect(Identity, Identity.make(allowedEmails, options));
    static readonly routes = Identity.pipe(Effect.map(Struct.get('routes')), Layer.unwrap);

    // --- [READERS]

    static readonly user = Identity.use(({ read }) => read);
    static readonly session: Effect.Effect<Session, HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.use(({ read, allowed }) =>
        Effect.map(
            read,
            Option.match({
                onNone: (): Session => 'signedOut',
                onSome: (user): Session => (isAllowed(allowed, user) ? 'allowed' : 'signedIn'),
            }),
        ),
    ).pipe(Effect.withSpan('Identity.session'));
    static readonly requireSignedIn: Effect.Effect<User, HttpApiError.Unauthorized | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.user.pipe(Effect.flatMap((current) => Effect.fromOption(current, () => HttpApiError.Unauthorized.make())));
    static readonly requireAllowed: Effect.Effect<User, HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.use(({ read, allowed }) =>
        read.pipe(
            Effect.flatMap((current) => Effect.fromOption(current, () => HttpApiError.Unauthorized.make())),
            Effect.filterOrFail(
                (user) => isAllowed(allowed, user),
                () => HttpApiError.Forbidden.make(),
            ),
        ),
    );

    // --- [MIDDLEWARE]

    static readonly #middleware = <E extends HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable>(requirement: Effect.Effect<User, E, Identity | HttpServerRequest.HttpServerRequest>) =>
        Identity.useSync((identity) => {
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
        return { [ENV.provider]: serialized, [ENV.allowed]: yield* Schema.encodeEffect(Addresses)(allowedEmails) };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAllowed = (allowed: ReadonlySet<string>, user: User): boolean => Option.exists(user.email, (value) => allowed.has(String.toLowerCase(value)));
const nonEmpty = (value: string | undefined): Option.Option<string> => Option.filter(Option.fromUndefinedOr(value), String.isNonEmpty);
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
    Array.findFirst([raw.id, raw.sub, raw.common_name], Schema.is(Schema.NonEmptyString)).pipe(Option.map((id) => ({ id, email: nonEmpty(raw.email), name: nonEmpty(raw.name) })));
const providerRoutes = (logout: string, redactedHeaders: readonly string[]) => {
    const signOut = Effect.as(guardSignOut, Security.clearSiteData(Security.noStore(HttpServerResponse.redirect(logout))));
    return Layer.mergeAll(
        HttpRouter.addAll([HttpRouter.route('GET', Session.paths.signIn, redirectBack), HttpRouter.route('GET', Session.paths.signOut, signOut), HttpRouter.route('POST', Session.paths.signOut, signOut)]),
        Layer.effect(
            Headers.CurrentRedactedNames,
            Headers.CurrentRedactedNames.useSync((existing) => Array.dedupe([...existing, ...redactedHeaders])),
        ),
    );
};
const DEV_SHELL = '<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head><body><!--app-html--></body></html>';
const SignInPage = Html.component({
    name: 'SignInPage',
    props: Schema.Struct({ addresses: Schema.Array(Schema.String) }),
    model: Schema.Struct({}),
    message: Schema.Never,
}).make({
    init: () => ({}),
    update: ($) => $.model,
    head: () => [Head.title('Sign in'), HtmlHead.lang('en')],
    view: (h) =>
        h.form.attr('method', 'post').children(
            h.label(
                'Email ',
                h.input.attrs({
                    autocomplete: 'email',
                    autofocus: '',
                    list: 'allowed-emails',
                    name: 'email',
                    required: '',
                    type: 'email',
                }),
            ),
            h.datalist.id('allowed-emails').children(h.props.addresses.map((email) => h.option.key(email).attr('value', email))),
            ' ',
            h.button.attr('type', 'submit').children('Sign in'),
        ),
});
const developmentMode = (addresses: readonly string[]) => {
    const readCookie = HttpServerRequest.schemaCookies(DevelopmentCookie).pipe(Effect.map(Struct.get(DEVELOPMENT_COOKIE)), Effect.asSome);
    const htmlResponse = (status?: number) => HtmlServer.renderToHtml(SignInPage, { addresses }).pipe(Effect.map((rendered) => Security.noStore(HttpServerResponse.text(HtmlServer.document(DEV_SHELL, rendered), { contentType: 'text/html; charset=utf-8', ...(status === undefined ? {} : { status }) }))));
    const signOut = guardSignOut.pipe(
        Effect.andThen(redirectBack),
        Effect.map((response) => Security.clearSiteData(HttpServerResponse.expireCookieUnsafe(response, DEVELOPMENT_COOKIE, { path: '/' }))),
    );
    const signInPost = Effect.gen(function* () {
        yield* Security.crossOriginProtection();
        const { email } = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm);
        const encoded = yield* Effect.orDie(Schema.encodeEffect(UserJson)({ id: email, email: Option.some(email), name: Option.none() }));
        return HttpServerResponse.setCookieUnsafe(yield* redirectBack, DEVELOPMENT_COOKIE, encoded, { path: '/', httpOnly: true, sameSite: 'lax' });
    }).pipe(Effect.catchTag('SchemaError', () => htmlResponse(HttpStatus.fromLiteral('BadRequest'))));
    return {
        read: resolveUser(readCookie),
        routes: HttpRouter.addAll([HttpRouter.route('GET', Session.paths.signIn, htmlResponse()), HttpRouter.route('POST', Session.paths.signIn, signInPost), HttpRouter.route('GET', Session.paths.signOut, signOut), HttpRouter.route('POST', Session.paths.signOut, signOut)]),
    };
};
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
const noUser: Effect.Effect<Option.Option<User>> = Effect.succeedNone;
const rejectedToken = () => noUser;
const resolveUser = (read: Effect.Effect<Option.Option<User>, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
    read.pipe(
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], rejectedToken),
        Effect.catchReasons('JoseError', {
            InvalidToken: rejectedToken,
            AlgorithmNotAllowed: rejectedToken,
            SignatureVerificationFailed: rejectedToken,
            KeyNotFound: rejectedToken,
            AmbiguousKey: rejectedToken,
            ClaimValidationFailed: rejectedToken,
        }),
        Effect.tapError(Effect.logError),
        Effect.mapError(() => HttpApiError.ServiceUnavailable.make()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Identity };
