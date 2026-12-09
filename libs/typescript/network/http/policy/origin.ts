import { Effect, Option, Record, Schema } from 'effect';
import { HttpMethod, HttpServerRequest } from 'effect/http';
import { HttpSecurityError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const safeMethods = ['GET', 'HEAD', 'OPTIONS', 'TRACE'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Site = Schema.Literals(['same-origin', 'same-site', 'cross-site', 'none']);
const FetchMetadata = Schema.Struct({ origin: Schema.OptionFromOptionalKey(Schema.String), 'sec-fetch-site': Schema.OptionFromOptionalKey(Site) });

class OriginPolicy extends Schema.Class<OriginPolicy, { readonly brand: unique symbol }>('OriginPolicy')({
    trustedOrigins: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    allowSameSite: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
    safeMethods: Schema.Literals([...HttpMethod.all]).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(safeMethods)), Schema.withConstructorDefault(Effect.succeed(safeMethods))),
    hosts: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
}) {
    // --- [CONSTRUCTORS]

    readonly #trusted: ReadonlySet<string> = new Set(this.trustedOrigins.map(canonical));

    readonly #sites: Record<typeof Site.Type, boolean> = { 'same-origin': true, none: true, 'same-site': this.allowSameSite, 'cross-site': false };

    readonly #hosts: ReadonlySet<string> | undefined = this.hosts === undefined ? undefined : new Set(this.hosts);

    // --- [RULES]

    checkCrossOrigin(): Effect.Effect<void, HttpSecurityError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(metadata, ({ method, target, origin, 'sec-fetch-site': site }) => {
            const allowed = (HttpMethod.isHttpMethod(method) && this.safeMethods.includes(method)) || Option.exists(origin, (value) => this.#trusted.has(canonical(value))) || Option.match(site, { onSome: (value) => this.#sites[value], onNone: () => !Option.exists(origin, (value) => canonical(value) !== target) });
            return HttpSecurityError.of({ _tag: 'Origin', ...Record.getSomes({ origin, site }) }, target).pipe(Effect.when(Effect.succeed(!allowed)), Effect.asVoid);
        });
    }

    checkUpgrade(): Effect.Effect<void, HttpSecurityError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(metadata, ({ target, origin }) => HttpSecurityError.of({ _tag: 'Origin', ...Record.getSomes({ origin }) }, target).pipe(Effect.when(Effect.succeed(!Option.exists(origin, (value) => this.#trusted.has(canonical(value)) || canonical(value) === target))), Effect.asVoid));
    }

    checkAuthority(): Effect.Effect<void, HttpSecurityError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => {
            const allowed = this.#hosts === undefined || Option.exists(HttpServerRequest.toURL(request), ({ host, hostname }) => this.#hosts?.has(host) === true || this.#hosts?.has(hostname) === true);
            return HttpSecurityError.of({ _tag: 'Authority', ...Record.getSomes({ authority: Option.fromUndefinedOr(request.headers['host']) }) }, request.originalUrl).pipe(Effect.when(Effect.succeed(!allowed)), Effect.asVoid);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonical = (value: string): string =>
    Option.fromNullOr(URL.parse(value)).pipe(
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
    const decoded = yield* HttpServerRequest.schemaHeaders(FetchMetadata).pipe(Effect.mapError((cause) => HttpSecurityError.of({ _tag: 'Origin' }, target, cause)));
    return { method: request.method, target, ...decoded };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { OriginPolicy };
