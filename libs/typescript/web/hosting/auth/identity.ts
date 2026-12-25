import { CacheControl } from '@rasm/http/message/cache-control';
import { EgressPolicy } from '@rasm/http/policy/egress';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Array, type Cause, Config, Context, Duration, Effect, Function, Layer, Number, Option, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { Headers, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import type { JoseError } from 'effect/jose';
import { Head } from 'effect/ui';
import { Html, HtmlHead, HtmlServer } from 'effect/ui/html';
import { CurrentUser } from '#/auth/current-user';
import { RequireAllowed } from '#/auth/require-allowed';
import { RequireSignedIn } from '#/auth/require-signed-in';
import { Session } from '#/auth/session';
import { HostingError } from '#/errors';
import { ReservedNames } from '#/reserved-names';

// --- [VALUES] --------------------------------------------------------------------------

const CLOUDFLARE = { header: 'cf-access-jwt-assertion', cookie: 'CF_Authorization', algorithm: 'RS256', certs: '/cdn-cgi/access/certs', logout: '/cdn-cgi/access/logout', maxTokenLength: 16_384, clockTolerance: Duration.seconds(30) } as const;
const developmentCookie = 'development-user';
const LOCAL_ORIGIN = 'https://local.invalid';
const SCHEME_PREFIX = /^[a-z][\d+\-.a-z]*:/iv;
const UNSAFE_PATH_CHAR = /[\p{Cc}\\]/v;
const origins = OriginPolicy.make({});
const signOutOrigins = OriginPolicy.make({ safeMethods: [] });
const withNoStore = HttpServerResponse.setHeader('cache-control', CacheControl.noStore.header);

// --- [TYPES] ---------------------------------------------------------------------------

type State = typeof Session.State.Type;

const Header = Schema.NonEmptyString.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const Origin = Schema.NonEmptyString.pipe(
    Schema.decodeTo(Schema.URLFromString.check(Schema.makeFilter(({ href, origin, protocol }) => protocol === 'https:' && href === `${origin}/`, { expected: 'HTTPS origin or its host' })), {
        decode: SchemaGetter.transform((value: string) => (SCHEME_PREFIX.test(value) ? value : `https://${value}`)),
        encode: SchemaGetter.passthrough(),
    }),
);
const Logout = Schema.NonEmptyString.check(Schema.makeFilter((value) => !UNSAFE_PATH_CHAR.test(value) && (value.startsWith('/') ? !value.startsWith('//') && URL.parse(value, LOCAL_ORIGIN)?.origin === LOCAL_ORIGIN : URL.parse(value)?.protocol === 'https:'), { expected: 'relative path or HTTPS URL' }));
const Emails = Schema.NonEmptyString.pipe(Schema.Array, Schema.fromJsonString);
const CloudflareClaims = Schema.Struct({ sub: Schema.optionalKey(Schema.String), common_name: Schema.optionalKey(Schema.String), email: Schema.optionalKey(Schema.String), name: Schema.optionalKey(Schema.String) });
const UserJson = Schema.fromJsonString(CurrentUser.User);
const SignInForm = Schema.Struct({ email: Schema.Trim.check(Schema.isNonEmpty()) });
const Provider = Schema.TaggedUnion({ CloudflareAccess: { teamDomain: Origin, audience: Schema.NonEmptyString }, ForwardAuth: { id: Header, email: Header, logout: Logout, name: Schema.optionalKey(Header) } }).check(
    Schema.makeFilter((value) => value._tag !== 'ForwardAuth' || (value.id !== value.email && value.name !== value.id && value.name !== value.email), { expected: 'distinct ForwardAuth header names' }),
);
const ProviderJson = Schema.fromJsonString(Provider);

class Identity extends Context.Service<Identity>()('@rasm/web-hosting/auth/identity', {
    make: Effect.fnUntraced(function* ({ allowedEmails }: { readonly allowedEmails: readonly string[] }, options?: { readonly development?: boolean }) {
        const [identityProvider, emails] = yield* Effect.all([Config.option(Config.schema(ProviderJson, ReservedNames.variables.identityProvider)), Config.schema(Emails, ReservedNames.variables.allowedEmails).pipe(Config.withDefault(allowedEmails))]);
        const allowlist = new Set(emails.map(String.toLowerCase));
        const htmlResponse = (status?: number) =>
            HtmlServer.renderToHtml(SignInPage, { emails }).pipe(
                Effect.map((rendered) =>
                    withNoStore(HttpServerResponse.text(HtmlServer.document('<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head><body><!--app-html--></body></html>', rendered), { contentType: 'text/html; charset=utf-8', status })),
                ),
            );
        const signInPost = Effect.gen(function* () {
            yield* origins.checkCrossOrigin();
            const { email } = yield* HttpServerRequest.schemaBodyUrlParams(SignInForm);
            const encodedUser = yield* Effect.orDie(encodeUser({ id: email, email: Option.some(email), name: Option.none() }));
            return HttpServerResponse.setCookieUnsafe(yield* redirectBack, developmentCookie, encodedUser, { path: '/', httpOnly: true, sameSite: 'lax' });
        }).pipe(Effect.catchTag('SchemaError', () => htmlResponse(HttpStatus.fromLiteral('BadRequest'))));
        yield* Option.isNone(identityProvider) && options?.development !== true && allowlist.size > 0 ? HostingError.of({ _tag: 'Unconfigured' }, 'Identity') : Effect.void;
        const { user, routes } = yield* Option.match(identityProvider, {
            onNone: () =>
                Effect.succeed(
                    options?.development === true
                        ? {
                              user: resolveUser(HttpServerRequest.HttpServerRequest.use(({ cookies }) => Record.get(cookies, developmentCookie).pipe(Effect.fromOption, Effect.flatMap(decodeUser), Effect.asSome))),
                              routes: HttpRouter.addAll([HttpRouter.route('GET', Session.paths.signIn, htmlResponse()), HttpRouter.route('POST', Session.paths.signIn, signInPost), ...redirectBack.pipe(Effect.map(HttpServerResponse.expireCookieUnsafe(developmentCookie, { path: '/' })), signOut)]),
                          }
                        : { user: noUser(), routes: Layer.empty },
                ),
            onSome: (provider) =>
                Provider.match(provider, {
                    CloudflareAccess: Effect.fnUntraced(function* ({ teamDomain, audience }) {
                        const [{ Jwks, Jwt }, signature] = yield* Effect.all([Effect.promise(() => import('effect/jose')), Signature.Signature]);
                        const jwks = yield* Jwks.makeRemote({ url: new URL(CLOUDFLARE.certs, teamDomain).href }).pipe(Effect.provide(EgressPolicy.layer({ hosts: [teamDomain.hostname] })));
                        const verifyUser = Effect.gen(function* () {
                            const { headers, cookies } = yield* HttpServerRequest.HttpServerRequest;
                            const token = yield* Option.firstSomeOf([Headers.get(headers, CLOUDFLARE.header), Record.get(cookies, CLOUDFLARE.cookie)]).pipe(Option.filter(Function.flow(String.length, Number.isLessThanOrEqualTo(CLOUDFLARE.maxTokenLength))), Effect.fromOption);
                            const { claims } = yield* Jwt.verifyWithKeySet(CloudflareClaims, token, { issuer: teamDomain.origin, audience, algorithms: [CLOUDFLARE.algorithm], requiredClaims: ['exp'], clockTolerance: CLOUDFLARE.clockTolerance });
                            return normalizeUser(claims);
                        }).pipe(Effect.provideService(Jwks.Jwks, jwks), Effect.provideService(Signature.Signature, signature));
                        return { user: verifyUser, logout: CLOUDFLARE.logout, redactedHeaders: [CLOUDFLARE.header] };
                    }),
                    ForwardAuth: ({ id, email, name, logout }) =>
                        Effect.succeed({ user: Effect.map(HttpServerRequest.HttpServerRequest, ({ headers }) => normalizeUser({ id: headers[id], email: headers[email], name: name === undefined ? undefined : headers[name] })), logout, redactedHeaders: [id, email, ...(name === undefined ? [] : [name])] }),
                }).pipe(
                    Effect.map(({ user: readUser, logout, redactedHeaders }) => ({
                        user: resolveUser(readUser),
                        routes: Layer.mergeAll(
                            HttpRouter.addAll([HttpRouter.route('GET', Session.paths.signIn, redirectBack), ...HttpServerResponse.redirect(logout).pipe(withNoStore, Effect.succeed, signOut)]),
                            Layer.effect(Headers.CurrentRedactedNames, Headers.CurrentRedactedNames.useSync(Array.union(redactedHeaders))),
                        ),
                    })),
                ),
        });
        return { user, allowlist, routes };
    }),
}) {
    static readonly layer = (...input: Parameters<typeof Identity.make>) =>
        Identity.pipe(
            Effect.map(Struct.get('routes')),
            Layer.unwrap,
            Layer.provideMerge(Layer.merge(Layer.effect(RequireSignedIn, Identity.#middleware(Identity.requireSignedIn)), Layer.effect(RequireAllowed, Identity.#middleware(Identity.requireAllowed)))),
            Layer.provideMerge(Layer.effect(Identity, Identity.make(...input))),
        );

    static readonly user = Identity.use(Struct.get('user'));
    static readonly session: Effect.Effect<State, HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.use(({ user, allowlist }) =>
        Effect.map(user, Option.match({ onNone: (): State => 'signedOut', onSome: (currentUser): State => (isAllowed(allowlist, currentUser) ? 'allowed' : 'signedIn') })),
    ).pipe(Effect.withSpan('Identity.session'));
    static readonly requireSignedIn: Effect.Effect<typeof CurrentUser.Service, HttpApiError.Unauthorized | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.user.pipe(Effect.flatMap((currentUser) => Effect.fromOption(currentUser, () => HttpApiError.Unauthorized.make())));
    static readonly requireAllowed: Effect.Effect<typeof CurrentUser.Service, HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable, Identity | HttpServerRequest.HttpServerRequest> = Identity.use(({ allowlist }) =>
        Identity.requireSignedIn.pipe(
            Effect.filterOrFail(
                (user) => isAllowed(allowlist, user),
                () => HttpApiError.Forbidden.make(),
            ),
        ),
    );

    static readonly #middleware = <E extends HttpApiError.Unauthorized | HttpApiError.Forbidden | HttpApiError.ServiceUnavailable>(requirement: Effect.Effect<typeof CurrentUser.Service, E, Identity | HttpServerRequest.HttpServerRequest>) =>
        Identity.useSync((identity) => {
            const resolve = origins.checkCrossOrigin().pipe(
                Effect.catchTag('HttpError', () => HttpApiError.Forbidden.make()),
                Effect.andThen(requirement),
                Effect.provideService(Identity, identity),
            );
            return <A, E2, R>(effect: Effect.Effect<A, E2, R>) =>
                effect.pipe(
                    Effect.provideServiceEffect(CurrentUser, resolve),
                    HttpEffect.withPreResponseHandler((_, response) => response.pipe(withNoStore, Effect.succeed)),
                );
        });

    static readonly encodeEnv = Effect.fnUntraced(function* (provider: typeof Provider.Encoded, allowedEmails?: readonly string[]) {
        return { [ReservedNames.variables.identityProvider]: yield* decodeProvider(provider).pipe(Effect.flatMap(encodeProvider)), ...(allowedEmails !== undefined && { [ReservedNames.variables.allowedEmails]: yield* encodeEmails(allowedEmails) }) };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeProvider = Schema.encodeEffect(ProviderJson);
const decodeProvider = Schema.decodeEffect(Provider);
const encodeUser = Schema.encodeEffect(UserJson);
const decodeUser = Schema.decodeEffect(UserJson);
const encodeEmails = Schema.encodeEffect(Emails);
const isNonEmpty = Schema.is(Schema.NonEmptyString);

const signOut = <E, R>(response: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>) => Array.map(['GET', 'POST'] as const, (method) => HttpRouter.route(method, Session.paths.signOut, signOutOrigins.checkCrossOrigin().pipe(Effect.andThen(response), Effect.map(ResponsePolicy.clearSiteData()))));
const isAllowed = (allowlist: ReadonlySet<string>, user: typeof CurrentUser.Service): boolean => Option.exists(user.email, (value) => allowlist.has(String.toLowerCase(value)));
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
            withNoStore,
        ),
    ),
);
const normalizeUser = (claims: { readonly id?: string | undefined; readonly sub?: string | undefined; readonly common_name?: string | undefined; readonly email?: string | undefined; readonly name?: string | undefined }): Option.Option<typeof CurrentUser.Service> =>
    Array.findFirst([claims.id, claims.sub, claims.common_name], isNonEmpty).pipe(Option.map((id) => ({ id, email: nonEmpty(claims.email), name: nonEmpty(claims.name) })));
const SignInPage = Html.component({ name: 'SignInPage', props: Schema.Struct({ emails: Schema.Array(Schema.String) }), model: Schema.Struct({}), message: Schema.Never }).make({
    init: () => ({}),
    update: ($) => $.model,
    head: () => [Head.title('Sign in'), HtmlHead.lang('en')],
    view: (h) =>
        h.form
            .attr('method', 'post')
            .children(
                h.label('Email ', h.input.attrs({ autocomplete: 'email', autofocus: '', list: 'allowed-emails', name: 'email', required: '', type: 'email' })),
                h.datalist.id('allowed-emails').children(h.props.emails.map((email) => h.option.key(email).attr('value', email))),
                ' ',
                h.button.attr('type', 'submit').children('Sign in'),
            ),
});
const noUser = Function.constant<Effect.Effect<Option.Option<typeof CurrentUser.Service>>>(Effect.succeedNone);
const resolveUser = (user: Effect.Effect<Option.Option<typeof CurrentUser.Service>, Cause.NoSuchElementError | Schema.SchemaError | JoseError.JoseError, HttpServerRequest.HttpServerRequest>) =>
    user.pipe(
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], noUser),
        Effect.catchReasons('JoseError', { InvalidToken: noUser, AlgorithmNotAllowed: noUser, SignatureVerificationFailed: noUser, KeyNotFound: noUser, AmbiguousKey: noUser, ClaimValidationFailed: noUser }),
        Effect.tapError(Effect.logError),
        Effect.mapError(() => HttpApiError.ServiceUnavailable.make()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Identity };
