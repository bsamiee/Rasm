import { Array, type Config, Effect, Layer, Option, Record, Result, Schema, String } from 'effect';
import { Headers, HttpMethod, HttpMiddleware, HttpRouter, HttpServerRequest, Url } from 'effect/http';
import { HttpError } from '#/errors';
import { HostPattern } from '#/policy/host-pattern';
import { withDefault } from '#/with-default';

// --- [TYPES] ---------------------------------------------------------------------------

const Site = Schema.Literals(['same-origin', 'same-site', 'cross-site', 'none']);
const OriginHeaders = Schema.Struct({ origin: Schema.OptionFromOptionalKey(Schema.String), upgrade: Schema.optionalKey(Schema.String), 'sec-fetch-site': Schema.OptionFromOptionalKey(Site) });

class OriginPolicy extends Schema.Class<OriginPolicy, { readonly brand: unique symbol }>('OriginPolicy')({
    trustedOrigins: withDefault(Schema.Array(Schema.NonEmptyString), []),
    allowSameSite: withDefault(Schema.Boolean, false),
    safeMethods: withDefault(Schema.Array(Schema.Literals([...HttpMethod.all])), ['GET', 'HEAD', 'OPTIONS', 'TRACE']),
    hosts: HostPattern.Text.pipe(Schema.Array, Schema.optionalKey),
}) {
    static readonly layer = (policy: ConstructorParameters<typeof OriginPolicy>[0]): Layer.Layer<never, never, HttpRouter.HttpRouter | HttpRouter.Request<'GlobalError', HttpError>> => HttpRouter.middleware(OriginPolicy.make(policy).middleware(), { global: true });

    static readonly layerConfig = (policy: Config.Config<OriginPolicy>): Layer.Layer<never, Config.ConfigError, HttpRouter.HttpRouter | HttpRouter.Request<'GlobalError', HttpError>> => policy.pipe(Effect.map(OriginPolicy.layer), Layer.unwrap);

    readonly #canonicalOrigins: ReadonlySet<string> = new Set(this.trustedOrigins.map(originOf));

    readonly #safeMethods: ReadonlySet<string> = new Set(this.safeMethods);

    readonly #allowedSites: Record<typeof Site.Type, boolean> = { 'same-origin': true, none: true, 'same-site': this.allowSameSite, 'cross-site': false };

    readonly #hosts = this.hosts && Array.filterMap(this.hosts, HostPattern.parse);

    checkCrossOrigin(): Effect.Effect<void, HttpError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(readRequest, (request) => this.#admit(request, request.isUpgrade ? request.isSameOrigin : this.#safeMethods.has(request.method) || Option.match(request.site, { onSome: (site) => this.#allowedSites[site], onNone: () => request.isSameOrigin || Option.isNone(request.origin) })));
    }

    checkUpgrade(): Effect.Effect<void, HttpError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(readRequest, (request) => this.#admit(request, request.isSameOrigin));
    }

    checkAuthority(): Effect.Effect<void, HttpError, HttpServerRequest.HttpServerRequest> {
        return HttpServerRequest.HttpServerRequest.use((request) => {
            const target = Option.flatMap(HttpServerRequest.toURL(request), (url) => Result.getSuccess(HostPattern.locate(url)));
            const isAdmitted = this.#hosts === undefined || this.#hosts.some((pattern) => Option.exists(target, (authority) => pattern.matches(authority)));
            return isAdmitted ? Effect.void : HttpError.of({ _tag: 'DisallowedAuthority', ...Record.getSomes({ authority: Headers.get(request.headers, 'host') }) }, request.originalUrl);
        });
    }

    middleware() {
        return HttpMiddleware.make((app) => this.checkAuthority().pipe(Effect.andThen(this.checkCrossOrigin()), Effect.andThen(app)));
    }

    #admit({ target, origin, site }: Effect.Success<typeof readRequest>, isTrusted: boolean) {
        return isTrusted || Option.exists(origin, (value) => this.#canonicalOrigins.has(originOf(value))) ? Effect.void : HttpError.of({ _tag: 'DisallowedOrigin', ...Record.getSomes({ origin, site }) }, target);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const originOf = (value: string): string =>
    Result.getSuccess(Url.fromString(value)).pipe(
        Option.map(({ origin }) => origin),
        Option.filter((origin) => origin !== 'null'),
        Option.getOrElse(() => value),
    );

const readRequest = Effect.gen(function* () {
    const request = yield* HttpServerRequest.HttpServerRequest;
    const target = Option.match(HttpServerRequest.toURL(request.modify({ url: request.originalUrl })), { onNone: () => request.originalUrl, onSome: ({ origin }) => origin });
    const { origin, upgrade = '', 'sec-fetch-site': site } = yield* HttpServerRequest.schemaHeaders(OriginHeaders).pipe(Effect.mapError((cause) => HttpError.of({ _tag: 'DisallowedOrigin' }, target, cause)));
    return { method: request.method, target, origin, site, isUpgrade: String.toLowerCase(upgrade) === 'websocket', isSameOrigin: Option.exists(origin, (value) => originOf(value) === target) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { OriginPolicy };
