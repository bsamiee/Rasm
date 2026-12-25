import { type Config, Effect, Layer, Option, Record, Result, Schema, String } from 'effect';
import { Headers, HttpMethod, HttpMiddleware, HttpRouter, HttpServerRequest, Url } from 'effect/http';
import { defaultField } from '#/default-field';
import { HttpError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

const Site = Schema.Literals(['same-origin', 'same-site', 'cross-site', 'none']);
const FetchMetadata = Schema.Struct({ origin: Schema.OptionFromOptionalKey(Schema.String), 'sec-fetch-site': Schema.OptionFromOptionalKey(Site) });

class OriginPolicy extends Schema.Class<OriginPolicy, { readonly brand: unique symbol }>('OriginPolicy')({
    trustedOrigins: defaultField(Schema.Array(Schema.NonEmptyString), []),
    allowSameSite: defaultField(Schema.Boolean, false),
    safeMethods: defaultField(Schema.Array(Schema.Literals([...HttpMethod.all])), ['GET', 'HEAD', 'OPTIONS', 'TRACE']),
    hosts: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
}) {
    static readonly layer = (policy: ConstructorParameters<typeof OriginPolicy>[0]): Layer.Layer<never, never, HttpRouter.HttpRouter | HttpRouter.Request<'GlobalError', HttpError>> => HttpRouter.middleware(OriginPolicy.make(policy).middleware(), { global: true });

    static readonly layerConfig = (policy: Config.Config<OriginPolicy>): Layer.Layer<never, Config.ConfigError, HttpRouter.HttpRouter | HttpRouter.Request<'GlobalError', HttpError>> => policy.pipe(Effect.map(OriginPolicy.layer), Layer.unwrap);

    readonly #trusted: ReadonlySet<string> = new Set(this.trustedOrigins.map(canonical));

    readonly #sites: Record<typeof Site.Type, boolean> = { 'same-origin': true, none: true, 'same-site': this.allowSameSite, 'cross-site': false };

    readonly #hosts: ReadonlySet<string> = new Set(this.hosts);

    checkCrossOrigin(): Effect.Effect<void, HttpError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(metadata, ({ method, target, origin, parsed, 'sec-fetch-site': site }) =>
            (HttpMethod.isHttpMethod(method) && this.safeMethods.includes(method)) || Option.exists(parsed, (value) => this.#trusted.has(value)) || Option.match(site, { onSome: (value) => this.#sites[value], onNone: () => !Option.exists(parsed, (value) => value !== target) })
                ? Effect.void
                : HttpError.of({ _tag: 'Origin', ...Record.getSomes({ origin, site }) }, target),
        );
    }

    checkUpgrade(): Effect.Effect<void, HttpError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(metadata, ({ target, origin, parsed }) => (Option.exists(parsed, (value) => this.#trusted.has(value) || value === target) ? Effect.void : HttpError.of({ _tag: 'Origin', ...Record.getSomes({ origin }) }, target)));
    }

    checkAuthority(): Effect.Effect<void, HttpError, HttpServerRequest.HttpServerRequest> {
        return HttpServerRequest.HttpServerRequest.use((request) =>
            this.hosts === undefined || Option.exists(HttpServerRequest.toURL(request), ({ host, hostname }) => this.#hosts.has(host) || this.#hosts.has(hostname)) ? Effect.void : HttpError.of({ _tag: 'Authority', ...Record.getSomes({ authority: Headers.get(request.headers, 'host') }) }, request.originalUrl),
        );
    }

    middleware() {
        const checkOrigin = HttpServerRequest.HttpServerRequest.use(({ headers }) => (String.toLowerCase(headers['upgrade'] ?? '') === 'websocket' ? this.checkUpgrade() : this.checkCrossOrigin()));
        return HttpMiddleware.make((app) => this.checkAuthority().pipe(Effect.andThen(checkOrigin), Effect.andThen(app)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonical = (value: string): string =>
    Result.getSuccess(Url.fromString(value)).pipe(
        Option.map(({ origin }) => origin),
        Option.filter((origin) => origin !== 'null'),
        Option.getOrElse(() => value),
    );

const metadata = Effect.gen(function* () {
    const request = yield* HttpServerRequest.HttpServerRequest;
    const target = HttpServerRequest.toURL(request.modify({ url: request.originalUrl })).pipe(
        Option.map(({ origin }) => origin),
        Option.getOrElse(() => request.originalUrl),
        canonical,
    );
    const decoded = yield* HttpServerRequest.schemaHeaders(FetchMetadata).pipe(Effect.mapError((cause) => HttpError.of({ _tag: 'Origin' }, target, cause)));
    return { method: request.method, target, ...decoded, parsed: Option.map(decoded.origin, canonical) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { OriginPolicy };
