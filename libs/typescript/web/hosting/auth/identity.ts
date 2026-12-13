import { Egress } from '@rasm/http/policy/egress';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Array, type Cause, Config, Context, Duration, Effect, Function, Layer, Number, Option, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { Headers, HttpClient, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { Jwks, type JoseError, Jwt } from 'effect/jose';
import { Head } from 'effect/ui';
import { Html, HtmlHead, HtmlServer } from 'effect/ui/html';
import type { App } from '#/app';
import { CurrentUser } from '#/auth/current-user';
import { Session } from '#/auth/session';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type State = typeof Session.State.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOUDFLARE = { header: 'cf-access-jwt-assertion', cookie: 'CF_Authorization', algorithm: 'RS256', certs: '/cdn-cgi/access/certs', logout: '/cdn-cgi/access/logout', maxTokenLength: 16_384, clockTolerance: Duration.seconds(30) } as const;
const DEVELOPMENT_COOKIE = 'development-user';
const variables = { provider: 'ACCESS', allowed: 'ALLOWED' } as const;
const LOCAL_ORIGIN = 'https://local.invalid';
const SCHEME_PREFIX = /^[a-z][a-z\d+.-]*:/iu;
const UNSAFE_PATH_CHAR = /[\\\p{Cc}]/u;
const origins = OriginPolicy.make({});
const signOutOrigins = OriginPolicy.make({ safeMethods: [] });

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
const UserJson = Schema.fromJsonString(CurrentUser.User);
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
const encodeProvider = Schema.encodeEffect(ProviderJson);
const decodeProvider = Schema.decodeEffect(Provider);
const encodeUser = Schema.encodeEffect(UserJson);
const decodeEgress = Schema.decodeEffect(Egress);
const encodeEmails = Schema.encodeEffect(Addresses);
const isNonEmpty = Schema.is(Schema.NonEmptyString);

// --- [SERVICES] ------------------------------------------------------------------------

class Identity extends Context.Service<Identity>()('@rasm/web-hosting/auth/identity', {
    make: Effect.fnUntraced(function* ({ allowedEmails }: NonNullable<App['access']>, options?: { readonly development?: boolean }) {
        const [configured, addresses] = yield* Effect.all([Config.option(Config.schema(ProviderJson, variables.provider)), Config.schema(Addresses, variables.allowed).pipe(Config.withDefault(allowedEmails))]);
        const allowed = new Set(addresses.map(String.toLowerCase));
        const htmlResponse = (status?: number) =>
            HtmlServer.renderToHtml(SignInPage, { addresses }).pipe(
                Effect.map((rendered) =>
                    ResponsePolicy.withNoStore(
                        HttpServerResponse.text(HtmlServer.document('<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head><body><!--app-html--></body></html>', rendered), {
                            contentType: 'text/html; charset=utf-8',
                            status,
                        }),
                    ),
                ),
            );
        const signInPost = Effect.gen(function* () {
            yield* origins.checkCrossOrigin();
            const { email } = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm);
            const encoded = yield* Effect.orDie(encodeUser({ id: email, email: Option.some(email), name: Option.none() }));
            return HttpServerResponse.setCookieUnsafe(yield* redirectBack, DEVELOPMENT_COOKIE, encoded, { path: '/', httpOnly: true, sameSite: 'lax' });
        }).pipe(Effect.catchTag('SchemaError', () => htmlResponse(HttpStatus.fromLiteral('BadRequest'))));
        yield* Option.isNone(configured) && options?.development !== true && allowed.size > 0 ? HostingError.of({ _tag: 'Unconfigured' }, 'Identity') : Effect.void;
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
                                          signOutOrigins.checkCrossOrigin().pipe(
                                              Effect.andThen(redirectBack),
                                              Effect.map((response) => ResponsePolicy.withClearSiteData(HttpServerResponse.expireCookieUnsafe(response, DEVELOPMENT_COOKIE, { path: '/' }))),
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
                        const [client, signature, egress] = yield* Effect.all([HttpClient.HttpClient, Signature.Signature, Effect.orDie(decodeEgress({ hosts: [teamDomain.hostname] }))]);
                        const jwks = yield* Jwks.makeRemote({ url: new URL(CLOUDFLARE.certs, teamDomain).href }).pipe(Effect.provideService(HttpClient.HttpClient, egress.client(client)));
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
                                ...(['GET', 'POST'] as const).map((method) => HttpRouter.route(method, Session.paths.signOut, Effect.as(signOutOrigins.checkCrossOrigin(), ResponsePolicy.withClearSiteData(ResponsePolicy.withNoStore(HttpServerResponse.redirect(logout)))))),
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
        const services = Layer.mergeAll(Layer.effect(CurrentUser.RequireSignedIn, Identity.#middleware(Identity.requireSignedIn)), Layer.effect(CurrentUser.RequireAllowed, Identity.#middleware(Identity.requireAllowed))).pipe(Layer.provideMerge(Layer.effect(Identity, Identity.make(...input))));
        return <A, E, R>(app: Layer.Layer<A, E, R>) => app.pipe(Layer.merge(Identity.pipe(Effect.map(Struct.get('routes')), Layer.unwrap)), HttpRouter.provideRequest(services), Layer.provide(services));
    };

    // --- [READERS]

    static readonly user = Identity.use(({ read }) => read);
    static readonly session: Effect.Effect<State, HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.use(({ read, allowed }) =>
        Effect.map(
            read,
            Option.match({
                onNone: (): State => 'signedOut',
                onSome: (user): State => (isAllowed(allowed, user) ? 'allowed' : 'signedIn'),
            }),
        ),
    ).pipe(Effect.withSpan('Identity.session'));
    static readonly requireSignedIn: Effect.Effect<typeof CurrentUser.Service, HttpApiError.Unauthorized | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.user.pipe(Effect.flatMap((current) => Effect.fromOption(current, () => HttpApiError.Unauthorized.make())));
    static readonly requireAllowed: Effect.Effect<typeof CurrentUser.Service, HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.use(({ read, allowed }) =>
        read.pipe(
            Effect.flatMap((current) => Effect.fromOption(current, () => HttpApiError.Unauthorized.make())),
            Effect.filterOrFail(
                (user) => isAllowed(allowed, user),
                () => HttpApiError.Forbidden.make(),
            ),
        ),
    );

    // --- [MIDDLEWARE]

    static readonly #middleware = <E extends HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable>(requirement: Effect.Effect<typeof CurrentUser.Service, E, Identity | HttpServerRequest.HttpServerRequest>) =>
        Identity.useSync((identity) => {
            const resolve = origins.checkCrossOrigin().pipe(
                Effect.catchTag('HttpSecurityError', () => HttpApiError.Forbidden.make()),
                Effect.andThen(requirement),
                Effect.provideService(Identity, identity),
            );
            return <A, E2, R>(effect: Effect.Effect<A, E2, R>) =>
                effect.pipe(
                    Effect.provideServiceEffect(CurrentUser, resolve),
                    HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(ResponsePolicy.withNoStore(response))),
                );
        });

    // --- [ENCODING]

    static readonly encodeEnv = Effect.fnUntraced(function* (provider: typeof Provider.Encoded, allowedEmails?: readonly string[]) {
        return {
            [variables.provider]: yield* decodeProvider(provider).pipe(Effect.flatMap(encodeProvider)),
            ...(allowedEmails === undefined ? {} : { [variables.allowed]: yield* encodeEmails(allowedEmails) }),
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAllowed = (allowed: ReadonlySet<string>, user: typeof CurrentUser.Service): boolean => Option.exists(user.email, (value) => allowed.has(String.toLowerCase(value)));
const nonEmpty = (value: string | undefined): Option.Option<string> => Option.filter(Option.fromUndefinedOr(value), String.isNonEmpty);
const redirectBack = HttpServerRequest.schemaSearchParams(Session.ReturnTo).pipe(
    Effect.option,
    Effect.map(
        Function.flow(
            Option.filter(({ return_to }) => !UNSAFE_PATH_CHAR.test(return_to)),
            Option.flatMapNullishOr(({ return_to }) => URL.parse(return_to, LOCAL_ORIGIN)),
            Option.filter(({ origin, pathname }) => origin === LOCAL_ORIGIN && !pathname.startsWith('//')),
            Option.match({ onNone: () => '/', onSome: ({ pathname, search, hash }) => `${pathname}${search}${hash}` }),
            HttpServerResponse.redirect,
            ResponsePolicy.withNoStore,
        ),
    ),
);
const normalizeUser = (raw: { readonly id?: string | undefined; readonly sub?: string | undefined; readonly common_name?: string | undefined; readonly email?: string | undefined; readonly name?: string | undefined }): Option.Option<typeof CurrentUser.Service> =>
    Array.findFirst([raw.id, raw.sub, raw.common_name], isNonEmpty).pipe(Option.map((id) => ({ id, email: nonEmpty(raw.email), name: nonEmpty(raw.name) })));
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
const noUser = Function.constant<Effect.Effect<Option.Option<typeof CurrentUser.Service>>>(Effect.succeedNone);
const resolveUser = (read: Effect.Effect<Option.Option<typeof CurrentUser.Service>, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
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
