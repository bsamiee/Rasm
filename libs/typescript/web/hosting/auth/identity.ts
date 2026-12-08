import { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Array, type Cause, Config, Context, Duration, Effect, Function, Layer, Match, Number, Option, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { Headers, HttpClient, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { Jwks, type JoseError, Jwt } from 'effect/jose';
import { Head } from 'effect/ui';
import { Html, HtmlHead, HtmlServer } from 'effect/ui/html';
import type { WebApp } from '#/app';
import { Session } from '#/auth/session';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type User = typeof Session.User.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOUDFLARE = { header: 'cf-access-jwt-assertion', cookie: 'CF_Authorization', algorithm: 'RS256', certs: '/cdn-cgi/access/certs', logout: '/cdn-cgi/access/logout', maxTokenLength: 16_384, clockTolerance: Duration.seconds(30) } as const;
const DEVELOPMENT_COOKIE = 'development-user';
const variables = { provider: 'ACCESS', allowed: 'ALLOWED' } as const;
const LOCAL_ORIGIN = 'https://local.invalid';
const SCHEME_PREFIX = /^[a-z][a-z\d+.-]*:/iu;
const UNSAFE_PATH_CHAR = /[\\\p{Cc}]/u;
const origins = OriginPolicy.make({});

// --- [MODELS] --------------------------------------------------------------------------

const Header = Schema.NonEmptyString.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const Origin = Schema.NonEmptyString.pipe(
    Schema.decodeTo(Schema.URLFromString.check(Schema.makeFilter(({ href, origin, protocol }) => protocol === 'https:' && href === `${origin}/`, { expected: 'HTTPS origin or its host' })), {
        decode: SchemaGetter.transform((stated: string) => (SCHEME_PREFIX.test(stated) ? stated : `https://${stated}`)),
        encode: SchemaGetter.passthrough(),
    }),
);
const Logout = Schema.NonEmptyString.check(Schema.makeFilter((value) => !UNSAFE_PATH_CHAR.test(value) && (value.startsWith('/') ? !value.startsWith('//') && URL.parse(value, LOCAL_ORIGIN)?.origin === LOCAL_ORIGIN : URL.parse(value)?.protocol === 'https:'), { expected: 'relative path or HTTPS URL' }));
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
    make: Effect.fnUntraced(function* ({ allowedEmails }: NonNullable<WebApp['access']>, options?: { readonly development?: boolean }) {
        const [configured, addresses] = yield* Effect.all([Config.option(Config.schema(ProviderJson, variables.provider)), Config.schema(Addresses, variables.allowed).pipe(Config.withDefault(allowedEmails))]);
        const allowed = new Set(addresses.map(String.toLowerCase));
        const htmlResponse = (status?: number) =>
            HtmlServer.renderToHtml(SignInPage, { addresses }).pipe(
                Effect.map((rendered) =>
                    ResponsePolicy.noStore(
                        HttpServerResponse.text(HtmlServer.document('<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head><body><!--app-html--></body></html>', rendered), {
                            contentType: 'text/html; charset=utf-8',
                            status,
                        }),
                    ),
                ),
            );
        const signInPost = Effect.gen(function* () {
            yield* origins.crossOrigin();
            const { email } = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm);
            const encoded = yield* Effect.orDie(Schema.encodeEffect(UserJson)({ id: email, email: Option.some(email), name: Option.none() }));
            return HttpServerResponse.setCookieUnsafe(yield* redirectBack, DEVELOPMENT_COOKIE, encoded, { path: '/', httpOnly: true, sameSite: 'lax' });
        }).pipe(Effect.catchTag('SchemaError', () => htmlResponse(HttpStatus.fromLiteral('BadRequest'))));
        yield* HostingError.of({ _tag: 'Unconfigured' }, 'Identity')().pipe(Effect.when(Effect.succeed(Option.isNone(configured) && options?.development !== true && allowed.size > 0)));
        const { read, routes } = yield* Option.match(configured, {
            onNone: () =>
                Effect.succeed(
                    options?.development === true
                        ? {
                              read: resolveUser(DevelopmentCookie.pipe(HttpServerRequest.schemaCookies, Effect.map(Struct.get(DEVELOPMENT_COOKIE)), Effect.asSome)),
                              routes: HttpRouter.addAll([
                                  HttpRouter.route('GET', Session.paths.signIn, htmlResponse()),
                                  HttpRouter.route('POST', Session.paths.signIn, signInPost),
                                  ...(['GET', 'POST'] as const).map((method) =>
                                      HttpRouter.route(
                                          method,
                                          Session.paths.signOut,
                                          guardSignOut.pipe(
                                              Effect.andThen(redirectBack),
                                              Effect.map((response) => ResponsePolicy.clearSiteData(HttpServerResponse.expireCookieUnsafe(response, DEVELOPMENT_COOKIE, { path: '/' }))),
                                          ),
                                      ),
                                  ),
                              ]),
                          }
                        : { read: noUser(), routes: Layer.empty },
                ),
            onSome: (provider) =>
                Provider.match(provider, {
                    CloudflareAccess: Effect.fnUntraced(function* ({ teamDomain, audience }) {
                        const [client, signature] = yield* Effect.all([HttpClient.HttpClient, Signature.Signature]);
                        const jwks = yield* Jwks.makeRemote({ url: new URL(CLOUDFLARE.certs, teamDomain).href }).pipe(Effect.provideService(HttpClient.HttpClient, Egress.make({ hosts: [teamDomain.hostname] }).client(client)));
                        const verified = Effect.gen(function* () {
                            const { headers, cookies } = yield* HttpServerRequest.HttpServerRequest;
                            const token = yield* Option.firstSomeOf([Headers.get(headers, CLOUDFLARE.header), Record.get(cookies, CLOUDFLARE.cookie)]).pipe(Option.filter(Function.flow(String.length, Number.isLessThanOrEqualTo(CLOUDFLARE.maxTokenLength))), Effect.fromOption);
                            const { claims } = yield* Jwt.verifyWithKeySet(CloudflareClaims, token, { issuer: teamDomain.origin, audience, algorithms: [CLOUDFLARE.algorithm], requiredClaims: ['exp'], clockTolerance: CLOUDFLARE.clockTolerance });
                            return normalizeUser(claims);
                        }).pipe(Effect.provideService(Jwks.Jwks, jwks), Effect.provideService(Signature.Signature, signature));
                        return { read: verified, logout: CLOUDFLARE.logout, redactedHeaders: [CLOUDFLARE.header] };
                    }),
                    ForwardAuth: ({ id, email, name, logout }) =>
                        Effect.succeed({
                            read: Effect.map(HttpServerRequest.HttpServerRequest, ({ headers }) => normalizeUser({ id: headers[id], email: headers[email], name: name === undefined ? undefined : headers[name] })),
                            logout,
                            redactedHeaders: [id, email, ...(name === undefined ? [] : [name])],
                        }),
                }).pipe(
                    Effect.map(({ read: provided, logout, redactedHeaders }) => ({
                        read: resolveUser(provided),
                        routes: Layer.mergeAll(
                            HttpRouter.addAll([
                                HttpRouter.route('GET', Session.paths.signIn, redirectBack),
                                ...(['GET', 'POST'] as const).map((method) => HttpRouter.route(method, Session.paths.signOut, Effect.as(guardSignOut, ResponsePolicy.clearSiteData(ResponsePolicy.noStore(HttpServerResponse.redirect(logout)))))),
                            ]),
                            Layer.effect(
                                Headers.CurrentRedactedNames,
                                Headers.CurrentRedactedNames.useSync((existing) => Array.dedupe([...existing, ...redactedHeaders])),
                            ),
                        ),
                    })),
                ),
        });
        return { read, allowed, routes };
    }),
}) {
    // --- [DESCRIPTORS]

    static readonly variables = variables;

    // --- [LAYERS]

    static readonly provide = (...input: Parameters<typeof Identity.make>) => {
        const services = Layer.mergeAll(Layer.effect(Session.RequireSignedIn, Identity.#middleware(Identity.requireSignedIn)), Layer.effect(Session.RequireAllowed, Identity.#middleware(Identity.requireAllowed))).pipe(Layer.provideMerge(Layer.effect(Identity, Identity.make(...input))));
        return <A, E, R>(app: Layer.Layer<A, E, R>) => app.pipe(Layer.merge(Identity.pipe(Effect.map(Struct.get('routes')), Layer.unwrap)), HttpRouter.provideRequest(services), Layer.provide(services));
    };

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
            const resolve = origins.crossOrigin().pipe(
                Effect.catchTag('HttpSecurityError', () => HttpApiError.Forbidden.make()),
                Effect.andThen(requirement),
                Effect.provideService(Identity, identity),
            );
            return <A, E2, R>(effect: Effect.Effect<A, E2, R>) =>
                effect.pipe(
                    Effect.provideServiceEffect(Session.CurrentUser, resolve),
                    HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(ResponsePolicy.noStore(response))),
                );
        });

    // --- [ENCODING]

    static readonly encodeEnv = Effect.fnUntraced(function* (provider: typeof Provider.Encoded, allowedEmails?: readonly string[]) {
        return {
            [variables.provider]: yield* Schema.decodeEffect(Provider)(provider).pipe(Effect.flatMap(Schema.encodeEffect(ProviderJson))),
            ...(allowedEmails === undefined ? {} : { [variables.allowed]: yield* Schema.encodeEffect(Addresses)(allowedEmails) }),
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAllowed = (allowed: ReadonlySet<string>, user: User): boolean => Option.exists(user.email, (value) => allowed.has(String.toLowerCase(value)));
const nonEmpty = (value: string | undefined): Option.Option<string> => Option.filter(Option.fromUndefinedOr(value), String.isNonEmpty);
const guardSignOut = Effect.flatMap(HttpServerRequest.HttpServerRequest, ({ method, headers, originalUrl }) =>
    Match.value({ method, site: headers['sec-fetch-site'] }).pipe(
        Match.whenOr({ method: 'GET', site: undefined }, { method: 'GET', site: 'same-origin' }, { method: 'GET', site: 'none' }, () => Effect.void),
        Match.whenOr({ method: 'GET' }, { method: 'HEAD' }, ({ site }) => Effect.fail(HttpSecurityError.of({ _tag: 'Origin', origin: `sec-fetch-site ${site}` }, originalUrl))),
        Match.orElse(() => origins.crossOrigin()),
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
            ResponsePolicy.noStore,
        ),
    ),
);
const normalizeUser = (raw: { readonly id?: string | undefined; readonly sub?: string | undefined; readonly common_name?: string | undefined; readonly email?: string | undefined; readonly name?: string | undefined }): Option.Option<User> =>
    Array.findFirst([raw.id, raw.sub, raw.common_name], Schema.is(Schema.NonEmptyString)).pipe(Option.map((id) => ({ id, email: nonEmpty(raw.email), name: nonEmpty(raw.name) })));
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
const noUser = Function.constant<Effect.Effect<Option.Option<User>>>(Effect.succeedNone);
const resolveUser = (read: Effect.Effect<Option.Option<User>, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
    read.pipe(
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], noUser),
        Effect.catchReasons('JoseError', {
            InvalidToken: noUser,
            AlgorithmNotAllowed: noUser,
            SignatureVerificationFailed: noUser,
            KeyNotFound: noUser,
            AmbiguousKey: noUser,
            ClaimValidationFailed: noUser,
        }),
        Effect.tapError(Effect.logError),
        Effect.mapError(() => HttpApiError.ServiceUnavailable.make()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Identity };
