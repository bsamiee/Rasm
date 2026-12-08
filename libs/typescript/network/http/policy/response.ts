import { Array, Duration, Effect, Function, Match, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Headers, HttpEffect, HttpMiddleware, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { isValidKeyStr, serializeDictionary, Token } from 'structured-headers';
import { CacheControl } from '#/message/cache-control';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = readonly string[] | boolean | string | undefined;
type Directives = NonNullable<ResponsePolicy['contentSecurity']>;
type Nonces = { readonly [K in keyof typeof nonceTargets]: Option.Option<typeof Nonce.Type> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const nonceTargets = {
    script: { primary: 'script-src', candidates: ['script-src-elem', 'script-src'] },
    style: { primary: 'style-src', candidates: ['style-src-elem'] },
} as const;
const contentSecurityHeaders = { contentSecurity: 'Content-Security-Policy', contentSecurityReportOnly: 'Content-Security-Policy-Report-Only' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Sources = Schema.String.check(Schema.isPattern(/^[[!-~]--[;,]]+$/v)).pipe(Schema.Array, Schema.optionalKey);
const isSources = Schema.is(Schema.Array(Schema.String));
const Nonce = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9+/_-]+={0,2}$/u)).pipe(Schema.brand('Nonce'));
const DictionaryKey = Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'an RFC 8941 dictionary key' }));
const AllowlistKeyword = Schema.Literals(['self', '*']);
const isAllowlistKeyword = Schema.is(AllowlistKeyword);
const ContentSecurity = Schema.Struct({
    'default-src': Sources,
    'script-src': Sources,
    'script-src-elem': Sources,
    'script-src-attr': Sources,
    'style-src': Sources,
    'style-src-elem': Sources,
    'style-src-attr': Sources,
    'img-src': Sources,
    'font-src': Sources,
    'connect-src': Sources,
    'media-src': Sources,
    'object-src': Sources,
    'frame-src': Sources,
    'child-src': Sources,
    'worker-src': Sources,
    'manifest-src': Sources,
    'base-uri': Sources,
    'form-action': Sources,
    'frame-ancestors': Sources,
    'trusted-types': Sources,
    'require-trusted-types-for': Sources,
    sandbox: Schema.Union([Schema.Boolean, Schema.Array(Schema.String.check(Schema.isPattern(/^[a-z-]+$/u)))]).pipe(Schema.optionalKey),
    'upgrade-insecure-requests': Schema.Boolean.pipe(Schema.optionalKey),
    'report-to': Schema.String.check(Schema.isPattern(/^[A-Za-z0-9_!#$%&'*+.^`|~-]+$/u)).pipe(Schema.optionalKey),
}).pipe(Schema.optionalKey);

class ResponsePolicy extends Schema.Class<ResponsePolicy, { readonly brand: unique symbol }>('ResponsePolicy')({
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
    permissionsPolicy: Schema.Record(DictionaryKey, Schema.Array(Schema.Union([AllowlistKeyword, Schema.TemplateLiteral(['https://', Schema.String]), Schema.TemplateLiteral(['http://', Schema.String])]))).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
    reportingEndpoints: Schema.Record(DictionaryKey, Schema.URLFromString).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
    contentSecurity: ContentSecurity,
    contentSecurityReportOnly: ContentSecurity,
    nonceStyles: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
}) {
    // --- [RESPONSES]

    static readonly noStore = HttpServerResponse.setHeader('Cache-Control', Effect.runSync(Schema.encodeEffect(CacheControl)(CacheControl.noStore)));

    static readonly clearSiteData = HttpServerResponse.setHeader('Clear-Site-Data', '"cookies", "storage", "cache"');

    static readonly mergeContentSecurity = (base: Directives, overrides: Directives): Directives => {
        const held: Record.ReadonlyRecord<string, Value> = { ...base };
        const extra: Record.ReadonlyRecord<string, Value> = { ...overrides };
        const merged: { readonly [K in keyof Directives as readonly string[] extends Directives[K] ? K : never]?: readonly string[] } = Record.filterMap(extra, (value, directive) => (isSources(value) && isSources(held[directive]) ? Result.succeed(sources(held[directive], value)) : Result.failVoid));
        return { ...base, ...overrides, ...merged };
    };

    static readonly #nonce = SecureRandom.SecureRandom.pipe(
        Effect.flatMap((random) => random.randomBytes(16)),
        Effect.map((bytes) => Nonce.make(bytes.toBase64())),
    );

    static readonly #serialize = (directives: Directives, nonces: Nonces): string =>
        Record.collect(
            Struct.keys(nonceTargets).reduce<Record.ReadonlyRecord<string, Value>>(
                (held, kind) =>
                    Option.match(nonces[kind], {
                        onNone: () => held,
                        onSome: (nonce) => ({
                            ...held,
                            ...Record.fromIterableWith(
                                Array.match(
                                    nonceTargets[kind].candidates.filter((key) => isSources(held[key])),
                                    { onEmpty: () => nonceTargets[kind].candidates.slice(-1), onNonEmpty: Function.identity },
                                ),
                                (key) => [key, sources(Option.getOrElse(Array.findFirst([held[key], held[nonceTargets[kind].primary], held['default-src']], isSources), Array.empty), [`'nonce-${nonce}'`])],
                            ),
                        }),
                    }),
                { ...directives },
            ),
            (directive, value) =>
                Match.value(value).pipe(
                    Match.when(true, () => directive),
                    Match.when(Predicate.isString, (group) => `${directive} ${group}`),
                    Match.when(isSources, (tokens) =>
                        Array.match(sources(tokens, []), {
                            onEmpty: () => Match.value(directive).pipe(Match.when('sandbox', Function.constant(directive)), Match.when('require-trusted-types-for', Function.constUndefined), Match.orElse(Function.constant(`${directive} 'none'`))),
                            onNonEmpty: (listed) => `${directive} ${listed.join(' ')}`,
                        }),
                    ),
                    Match.orElse(Function.constUndefined),
                ),
        )
            .filter(Predicate.isNotUndefined)
            .join('; ');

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
                'Permissions-Policy': serializeDictionary(Record.map(this.permissionsPolicy, (allowlist) => [allowlist.map((entry): [string | Token, Map<string, never>] => [isAllowlistKeyword(entry) ? new Token(entry) : entry, new Map<string, never>()]), new Map<string, never>()])),
                'Reporting-Endpoints': serializeDictionary(Record.map(this.reportingEndpoints, (url) => url.href)),
            },
            (value): value is string => Predicate.isString(value) && String.isNonEmpty(value),
        ),
    );

    static readonly #unissued: Nonces = { script: Option.none(), style: Option.none() };

    static readonly #https = (request: Option.Option<HttpServerRequest.HttpServerRequest>) =>
        request.pipe(
            Option.flatMap(HttpServerRequest.toURL),
            Option.exists(({ protocol }) => protocol === 'https:'),
        );

    // --- [OPERATIONS]

    headers(https: boolean, nonces: Nonces = ResponsePolicy.#unissued): Record.ReadonlyRecord<string, string> {
        return {
            ...this.#headers[https ? 'https' : 'http'],
            ...Record.getSomes(
                Record.mapKeys(
                    Record.map(contentSecurityHeaders, (_, field) => Option.map(Option.fromUndefinedOr(this[field]), (directives) => ResponsePolicy.#serialize(directives, nonces))),
                    (field) => contentSecurityHeaders[field],
                ),
            ),
        };
    }

    issue(): Effect.Effect<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly nonces: Nonces }, never, SecureRandom.SecureRandom> {
        return Effect.gen({ self: this }, function* () {
            const [request, script] = yield* Effect.all([Effect.serviceOption(HttpServerRequest.HttpServerRequest), this.contentSecurity === undefined && this.contentSecurityReportOnly === undefined ? Effect.succeedNone : Effect.asSome(ResponsePolicy.#nonce)]);
            const nonces = { script, style: Option.filter(script, () => this.nonceStyles) };
            return { headers: this.headers(ResponsePolicy.#https(request), nonces), nonces };
        });
    }

    middleware() {
        return HttpMiddleware.make(HttpEffect.withPreResponseHandler((request, response) => Effect.succeed(response.pipe(HttpServerResponse.setHeaders(Record.filter(this.headers(ResponsePolicy.#https(Option.some(request))), (_, name) => !Headers.has(response.headers, name)))))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sources = (base: readonly string[], extra: readonly string[]): readonly string[] => (Array.isReadonlyArrayNonEmpty(extra) && extra.every((token) => String.toLowerCase(token) === "'none'") ? [] : Array.dedupe([...base, ...extra]).filter((token) => String.toLowerCase(token) !== "'none'"));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ResponsePolicy };
