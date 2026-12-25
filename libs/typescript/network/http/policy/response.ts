import { Array, type Config, Duration, Effect, Layer, Option, Predicate, Record, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers, HttpEffect, HttpMiddleware, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { type InnerList, isValidKeyStr, serializeBoolean, serializeDictionary, serializeList, Token } from 'structured-headers';
import { defaultField } from '#/default-field';
import { isLifetime } from '#/lifetime';
import { ContentSecurity } from '#/policy/content-security';

// --- [VALUES] --------------------------------------------------------------------------

const contentSecurityHeaders = { 'Content-Security-Policy': 'contentSecurity', 'Content-Security-Policy-Report-Only': 'contentSecurityReportOnly' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Nonces = NonNullable<Parameters<typeof ContentSecurity.format>[1]>;

const DictionaryKey = Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'RFC 8941 dictionary key' }));
const AllowlistKeyword = Schema.Literals(['self', '*']);

class ResponsePolicy extends Schema.Class<ResponsePolicy, { readonly brand: unique symbol }>('ResponsePolicy')({
    frameOptions: defaultField(Schema.Literals(['DENY', 'SAMEORIGIN', false]), 'DENY'),
    referrerPolicy: defaultField(Schema.Literals(['no-referrer', 'no-referrer-when-downgrade', 'origin', 'origin-when-cross-origin', 'same-origin', 'strict-origin', 'strict-origin-when-cross-origin', 'unsafe-url', false]), 'strict-origin-when-cross-origin'),
    coop: defaultField(Schema.Literals(['same-origin', 'same-origin-allow-popups', 'unsafe-none', false]), false),
    corp: defaultField(Schema.Literals(['same-origin', 'same-site', 'cross-origin', false]), false),
    coep: defaultField(Schema.Literals(['require-corp', 'credentialless', 'unsafe-none', false]), false),
    originAgentCluster: defaultField(Schema.Boolean, true),
    hsts: defaultField(Schema.Union([Schema.Literal(false), Schema.Struct({ maxAge: Schema.DurationFromString.check(isLifetime), includeSubDomains: Schema.Boolean.pipe(Schema.optionalKey), preload: Schema.Boolean.pipe(Schema.optionalKey) })]), false),
    permissionsPolicy: defaultField(Schema.Record(DictionaryKey, Schema.Array(Schema.Union([AllowlistKeyword, Schema.TemplateLiteral([Schema.Literals(['https', 'http']), '://', Schema.String])]))), {}),
    reportingEndpoints: defaultField(Schema.Record(DictionaryKey, Schema.URLFromString), {}),
    contentSecurity: Schema.optionalKey(ContentSecurity),
    contentSecurityReportOnly: Schema.optionalKey(ContentSecurity),
    nonceStyles: defaultField(Schema.Boolean, false),
}) {
    static readonly layer = (policy: ConstructorParameters<typeof ResponsePolicy>[0]): Layer.Layer<never, never, HttpRouter.HttpRouter> => HttpRouter.middleware(ResponsePolicy.make(policy).middleware(), { global: true });

    static readonly layerConfig = (policy: Config.Config<ResponsePolicy>): Layer.Layer<never, Config.ConfigError, HttpRouter.HttpRouter> => policy.pipe(Effect.map(ResponsePolicy.layer), Layer.unwrap);

    static readonly clearSiteData = (kinds: readonly ('cache' | 'clientHints' | 'cookies' | 'executionContexts' | 'prefetchCache' | 'prerenderCache' | 'storage' | '*')[] = ['cookies', 'storage', 'cache']) => HttpServerResponse.setHeader('Clear-Site-Data', serializeList(kinds.map((kind) => [kind, new Map()])));

    static readonly #nonce = SecureRandom.SecureRandom.use(({ randomBytes }) => randomBytes(16)).pipe(Effect.map((bytes) => ContentSecurity.Nonce.make(Base64.encode(bytes))));

    static readonly #scheme = (request: Option.Option<HttpServerRequest.HttpServerRequest>) =>
        request.pipe(
            Option.flatMap(HttpServerRequest.toURL),
            Option.exists(({ protocol }) => protocol === 'https:'),
        )
            ? 'https'
            : 'http';

    readonly #headers = Record.map({ http: false as const, https: this.hsts }, (hsts) =>
        Record.filter(
            {
                'X-Content-Type-Options': 'nosniff',
                'Referrer-Policy': this.referrerPolicy,
                'Origin-Agent-Cluster': this.originAgentCluster && serializeBoolean(this.originAgentCluster),
                'X-Frame-Options': this.frameOptions,
                'Cross-Origin-Opener-Policy': this.coop,
                'Cross-Origin-Resource-Policy': this.corp,
                'Cross-Origin-Embedder-Policy': this.coep,
                'Strict-Transport-Security': hsts !== false && [`max-age=${Math.floor(Duration.toSeconds(hsts.maxAge))}`, ...(['includeSubDomains', 'preload'] as const).filter((directive) => hsts[directive] === true)].join('; '),
                'Permissions-Policy': serializeDictionary(Record.map(this.permissionsPolicy, (allowlist): InnerList => [allowlist.map((entry) => [Array.contains(AllowlistKeyword.literals, entry) ? new Token(entry) : entry, new Map()]), new Map()])),
                'Reporting-Endpoints': serializeDictionary(Record.map(this.reportingEndpoints, ({ href }) => href)),
            },
            Predicate.compose(Predicate.isString, String.isNonEmpty),
        ),
    );

    headers(scheme: NonNullable<HttpServerRequest.HttpServerRequest['protocol']>, nonces: Nonces = {}): Record.ReadonlyRecord<string, string> {
        return { ...this.#headers[scheme], ...Record.getSomes(Record.map(contentSecurityHeaders, (field) => Option.map(Option.fromUndefinedOr(this[field]), (directives) => ContentSecurity.format(directives, nonces)))) };
    }

    issue(): Effect.Effect<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly nonces: Nonces }, never, SecureRandom.SecureRandom> {
        return Effect.gen({ self: this }, function* () {
            const request = yield* Effect.serviceOption(HttpServerRequest.HttpServerRequest);
            const script = yield* Record.some(contentSecurityHeaders, (field) => this[field] !== undefined) ? ResponsePolicy.#nonce : Effect.undefined;
            const nonces = { script, style: this.nonceStyles ? script : undefined };
            return { headers: this.headers(ResponsePolicy.#scheme(request), nonces), nonces };
        });
    }

    middleware() {
        return HttpMiddleware.make(HttpEffect.withPreResponseHandler((request, response) => Effect.succeed(response.pipe(HttpServerResponse.setHeaders(Record.filter(this.headers(ResponsePolicy.#scheme(Option.some(request))), (_, name) => !Headers.has(response.headers, name)))))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ResponsePolicy };
