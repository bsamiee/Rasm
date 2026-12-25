import { Array, type Config, Effect, Layer, Option, Predicate, Record, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers, HttpEffect, HttpMiddleware, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { type InnerList, isValidKeyStr, serializeBoolean, serializeDictionary, serializeList, Token } from 'structured-headers';
import { DeltaSeconds } from '#/message/delta-seconds';
import { ContentSecurityPolicy } from '#/policy/content-security';
import { withDefault } from '#/with-default';

// --- [TYPES] ---------------------------------------------------------------------------

type Nonces = NonNullable<Parameters<typeof ContentSecurityPolicy.format>[1]>;

const DictionaryKey = Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'RFC 8941 dictionary key' }));
const AllowlistKeyword = Schema.Literals(['self', '*']);

class ResponsePolicy extends Schema.Class<ResponsePolicy, { readonly brand: unique symbol }>('ResponsePolicy')({
    frameOptions: withDefault(Schema.Literals(['DENY', 'SAMEORIGIN', false]), 'DENY'),
    referrerPolicy: withDefault(Schema.Literals(['no-referrer', 'no-referrer-when-downgrade', 'origin', 'origin-when-cross-origin', 'same-origin', 'strict-origin', 'strict-origin-when-cross-origin', 'unsafe-url', false]), 'strict-origin-when-cross-origin'),
    originAgentCluster: withDefault(Schema.Boolean, true),
    crossOriginOpenerPolicy: withDefault(Schema.Literals(['same-origin', 'same-origin-allow-popups', 'noopener-allow-popups', 'unsafe-none', false]), false),
    crossOriginResourcePolicy: withDefault(Schema.Literals(['same-origin', 'same-site', 'cross-origin', false]), false),
    crossOriginEmbedderPolicy: withDefault(Schema.Literals(['require-corp', 'credentialless', 'unsafe-none', false]), false),
    strictTransportSecurity: withDefault(Schema.Union([Schema.Literal(false), Schema.Struct({ maxAge: Schema.DurationFromString.pipe(Schema.decodeTo(Schema.toType(DeltaSeconds))), includeSubDomains: Schema.Boolean.pipe(Schema.optionalKey), preload: Schema.Boolean.pipe(Schema.optionalKey) })]), false),
    permissionsPolicy: withDefault(Schema.Record(DictionaryKey, Schema.Array(Schema.Union([AllowlistKeyword, Schema.TemplateLiteral([Schema.Literals(['https', 'http']), '://', Schema.String])]))), {}),
    reportingEndpoints: withDefault(Schema.Record(DictionaryKey, Schema.URLFromString), {}),
    contentSecurityPolicy: Schema.optionalKey(ContentSecurityPolicy),
    contentSecurityPolicyReportOnly: Schema.optionalKey(ContentSecurityPolicy),
    nonceStyles: withDefault(Schema.Boolean, false),
}) {
    static readonly layer = (policy: ConstructorParameters<typeof ResponsePolicy>[0]): Layer.Layer<never, never, HttpRouter.HttpRouter> => HttpRouter.middleware(ResponsePolicy.make(policy).middleware(), { global: true });

    static readonly layerConfig = (policy: Config.Config<ResponsePolicy>): Layer.Layer<never, Config.ConfigError, HttpRouter.HttpRouter> => policy.pipe(Effect.map(ResponsePolicy.layer), Layer.unwrap);

    static readonly clearSiteData = (kinds: readonly ('cache' | 'clientHints' | 'cookies' | 'executionContexts' | 'prefetchCache' | 'prerenderCache' | 'storage' | '*')[] = ['cookies', 'storage', 'cache']) => HttpServerResponse.setHeader('Clear-Site-Data', serializeList(kinds.map((kind) => [kind, new Map()])));

    readonly #constantHeaders = {
        'X-Content-Type-Options': 'nosniff',
        'Referrer-Policy': this.referrerPolicy,
        'Origin-Agent-Cluster': serializeBoolean(this.originAgentCluster),
        'X-Frame-Options': this.frameOptions,
        'Cross-Origin-Opener-Policy': this.crossOriginOpenerPolicy,
        'Cross-Origin-Resource-Policy': this.crossOriginResourcePolicy,
        'Cross-Origin-Embedder-Policy': this.crossOriginEmbedderPolicy,
        'Permissions-Policy': serializeDictionary(Record.map(this.permissionsPolicy, (allowlist): InnerList => [allowlist.map((entry) => [Array.contains(AllowlistKeyword.literals, entry) ? new Token(entry) : entry, new Map()]), new Map()])),
        'Reporting-Endpoints': serializeDictionary(Record.map(this.reportingEndpoints, ({ href }) => href)),
    };

    readonly #strictTransport = Option.liftPredicate(this.strictTransportSecurity, (policy) => policy !== false).pipe(Option.map((policy) => [`max-age=${secondsOf(policy.maxAge)}`, ...(['includeSubDomains', 'preload'] as const).filter((directive) => policy[directive] === true)].join('; ')));

    headers(scheme: NonNullable<HttpServerRequest.HttpServerRequest['protocol']>, nonces: Nonces = {}): Record.ReadonlyRecord<string, string> {
        return Record.filter(
            {
                ...this.#constantHeaders,
                'Strict-Transport-Security': scheme === 'https' && Option.getOrUndefined(this.#strictTransport),
                'Content-Security-Policy': this.contentSecurityPolicy && ContentSecurityPolicy.format(this.contentSecurityPolicy, nonces),
                'Content-Security-Policy-Report-Only': this.contentSecurityPolicyReportOnly && ContentSecurityPolicy.format(this.contentSecurityPolicyReportOnly, nonces),
            },
            Predicate.compose(Predicate.isString, String.isNonEmpty),
        );
    }

    issue(): Effect.Effect<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly nonces: Nonces }, never, SecureRandom.SecureRandom> {
        return Effect.gen({ self: this }, function* () {
            const request = yield* Effect.serviceOption(HttpServerRequest.HttpServerRequest);
            const script = yield* this.contentSecurityPolicy === undefined && this.contentSecurityPolicyReportOnly === undefined ? Effect.undefined : generateNonce;
            const nonces = { script, style: this.nonceStyles ? script : undefined };
            return { headers: this.headers(Option.match(request, { onNone: () => 'http', onSome: schemeOf }), nonces), nonces };
        });
    }

    middleware() {
        return HttpMiddleware.make(HttpEffect.withPreResponseHandler((request, response) => Effect.succeed(HttpServerResponse.setHeaders(response, { ...Headers.fromInput(this.headers(schemeOf(request))), ...response.headers }))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const secondsOf = Schema.encodeSync(DeltaSeconds);

const schemeOf = (request: HttpServerRequest.HttpServerRequest) => (Option.exists(HttpServerRequest.toURL(request), ({ protocol }) => protocol === 'https:') ? 'https' : 'http');

const generateNonce = SecureRandom.SecureRandom.use(({ randomBytes }) => randomBytes(16)).pipe(Effect.map((bytes) => ContentSecurityPolicy.Nonce.make(Base64.encode(bytes))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ResponsePolicy };
