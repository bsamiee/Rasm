import { Duration, Effect, Option, Predicate, Record, Schema, String } from 'effect';
import { Headers, HttpEffect, HttpMiddleware, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { isValidKeyStr, serializeDictionary, Token } from 'structured-headers';

// --- [MODELS] --------------------------------------------------------------------------

const DictionaryKey = Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'an RFC 8941 dictionary key' }));

class SecurityHeaders extends Schema.Class<SecurityHeaders, { readonly brand: unique symbol }>('SecurityHeaders')({
    frameOptions: Schema.Literals(['DENY', 'SAMEORIGIN', false]).pipe(Schema.withDecodingDefaultKey(Effect.succeed('DENY' as const)), Schema.withConstructorDefault(Effect.succeed('DENY' as const))),
    referrerPolicy: Schema.Literals(['no-referrer', 'no-referrer-when-downgrade', 'origin', 'origin-when-cross-origin', 'same-origin', 'strict-origin', 'strict-origin-when-cross-origin', 'unsafe-url', false]).pipe(
        Schema.withDecodingDefaultKey(Effect.succeed('strict-origin-when-cross-origin' as const)),
        Schema.withConstructorDefault(Effect.succeed('strict-origin-when-cross-origin' as const)),
    ),
    coop: Schema.Literals(['same-origin', 'same-origin-allow-popups', 'unsafe-none', false]).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false as const)), Schema.withConstructorDefault(Effect.succeed(false as const))),
    corp: Schema.Literals(['same-origin', 'same-site', 'cross-origin', false]).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false as const)), Schema.withConstructorDefault(Effect.succeed(false as const))),
    coep: Schema.Literals(['require-corp', 'credentialless', 'unsafe-none', false]).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false as const)), Schema.withConstructorDefault(Effect.succeed(false as const))),
    originAgentCluster: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true)), Schema.withConstructorDefault(Effect.succeed(true))),
    hsts: Schema.Union([
        Schema.Literal(false),
        Schema.Struct({
            maxAge: Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMaximum: true })),
            includeSubDomains: Schema.Boolean.pipe(Schema.optionalKey),
            preload: Schema.Boolean.pipe(Schema.optionalKey),
        }),
    ]).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false as const)), Schema.withConstructorDefault(Effect.succeed(false as const))),
    permissionsPolicy: Schema.Record(DictionaryKey, Schema.Array(Schema.Union([Schema.Literals(['self', '*']), Schema.TemplateLiteral(['https://', Schema.String]), Schema.TemplateLiteral(['http://', Schema.String])]))).pipe(
        Schema.withDecodingDefaultKey(Effect.succeed({})),
        Schema.withConstructorDefault(Effect.succeed({})),
    ),
    reportingEndpoints: Schema.Record(DictionaryKey, Schema.URLFromString).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
}) {
    // --- [RESPONSES]

    static readonly noStore = HttpServerResponse.setHeader('Cache-Control', 'private, no-store');

    static readonly clearSiteData = HttpServerResponse.setHeader('Clear-Site-Data', '"cookies", "storage", "cache"');

    readonly #headers = Record.map({ http: false, https: true }, (https) =>
        Record.filter(
            {
                'X-Content-Type-Options': 'nosniff',
                'Referrer-Policy': this.referrerPolicy,
                'Origin-Agent-Cluster': this.originAgentCluster && '?1',
                'X-Frame-Options': this.frameOptions,
                'Cross-Origin-Opener-Policy': this.coop,
                'Cross-Origin-Resource-Policy': this.corp,
                'Cross-Origin-Embedder-Policy': this.coep,
                'Strict-Transport-Security': https && this.hsts !== false && [`max-age=${Math.floor(Duration.toSeconds(this.hsts.maxAge))}`, this.hsts.includeSubDomains === true && 'includeSubDomains', this.hsts.preload === true && 'preload'].filter(Predicate.isString).join('; '),
                'Permissions-Policy': serializeDictionary(Record.map(this.permissionsPolicy, (allowlist) => [allowlist.map((entry): [string | Token, Map<string, never>] => [entry === 'self' || entry === '*' ? new Token(entry) : entry, new Map<string, never>()]), new Map<string, never>()])),
                'Reporting-Endpoints': serializeDictionary(Record.map(this.reportingEndpoints, (url) => url.href)),
            },
            (value): value is string => Predicate.isString(value) && String.isNonEmpty(value),
        ),
    );

    // --- [HEADERS]

    headersFor(request: Option.Option<HttpServerRequest.HttpServerRequest>): Record.ReadonlyRecord<string, string> {
        return this.#headers[Option.exists(request, (held) => held.protocol === 'https' || (held.protocol === undefined && Option.exists(HttpServerRequest.toURL(held), ({ protocol }) => protocol === 'https:'))) ? 'https' : 'http'];
    }

    get middleware() {
        return HttpMiddleware.make(HttpEffect.withPreResponseHandler((request, response) => Effect.succeed(response.pipe(HttpServerResponse.setHeaders(Record.filter(this.headersFor(Option.some(request)), (_, name) => !Headers.has(response.headers, name)))))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SecurityHeaders };
