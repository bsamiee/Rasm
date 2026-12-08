import { Effect, Option, Schema } from 'effect';
import { HttpServerRequest } from 'effect/http';
import { HttpSecurityError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class OriginPolicy extends Schema.Class<OriginPolicy, { readonly brand: unique symbol }>('OriginPolicy')({
    trustedOrigins: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    allowSameSite: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
    hosts: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
}) {
    // --- [CONSTRUCTORS]

    readonly #trusted: ReadonlySet<string> = new Set(this.trustedOrigins.map(canonical));

    readonly #hosts: ReadonlySet<string> | undefined = this.hosts === undefined ? undefined : new Set(this.hosts);

    // --- [RULES]

    get crossOrigin(): Effect.Effect<void, HttpSecurityError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => {
            const { origin, 'sec-fetch-site': site } = request.headers;
            const target = targetOf(request);
            const allowed =
                ['GET', 'HEAD', 'OPTIONS', 'TRACE'].includes(request.method) || (origin !== undefined && this.#trusted.has(canonical(origin))) || site === 'same-origin' || site === 'none' || (this.allowSameSite && site === 'same-site') || (site === undefined && (origin === undefined || canonical(origin) === target));
            return HttpSecurityError.of({ _tag: 'Origin', origin: origin ?? `sec-fetch-site ${site}` }, target).pipe(Effect.when(Effect.succeed(!allowed)), Effect.asVoid);
        });
    }

    get upgrade(): Effect.Effect<void, HttpSecurityError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => {
            const { origin } = request.headers;
            const target = targetOf(request);
            const allowed = origin !== undefined && (this.#trusted.has(canonical(origin)) || canonical(origin) === target);
            return HttpSecurityError.of({ _tag: 'Origin', origin: origin ?? 'absent' }, target).pipe(Effect.when(Effect.succeed(!allowed)), Effect.asVoid);
        });
    }

    get authority(): Effect.Effect<void, HttpSecurityError, HttpServerRequest.HttpServerRequest> {
        return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => {
            const allowed = this.#hosts === undefined || Option.exists(HttpServerRequest.toURL(request), ({ host, hostname }) => this.#hosts?.has(host) === true || this.#hosts?.has(hostname) === true);
            return HttpSecurityError.of({ _tag: 'Authority', authority: request.headers['host'] ?? 'absent' }, request.originalUrl).pipe(Effect.when(Effect.succeed(!allowed)), Effect.asVoid);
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

const targetOf = (request: HttpServerRequest.HttpServerRequest): string =>
    HttpServerRequest.toURL(request.modify({ url: request.originalUrl })).pipe(
        Option.map(({ origin }) => origin),
        Option.getOrElse(() => request.originalUrl),
        canonical,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { OriginPolicy };
