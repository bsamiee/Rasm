import { Array, Duration, Effect, Function, Match, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers, HttpEffect, HttpMiddleware, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { type InnerList, isValidKeyStr, serializeBoolean, serializeDictionary, Token } from 'structured-headers';
import { CacheControl } from '#/message/cache-control';

// --- [TYPES] ---------------------------------------------------------------------------

type Nonces = { readonly [K in keyof typeof nonceTargets]: Option.Option<typeof Nonce.Type> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const nonceTargets = {
    script: { primary: 'script-src', candidates: ['script-src-elem', 'script-src'] },
    style: { primary: 'style-src', candidates: ['style-src-elem'] },
} as const;
const contentSecurityHeaders = { 'Content-Security-Policy': 'contentSecurity', 'Content-Security-Policy-Report-Only': 'contentSecurityReportOnly' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Sources = Schema.String.check(Schema.isPattern(/^[[!-~]--[;,]]+$/v)).pipe(Schema.Array, Schema.optionalKey);
const Nonce = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9+/_-]+={0,2}$/u)).pipe(Schema.brand('Nonce'));
const DictionaryKey = Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'RFC 8941 dictionary key' }));
const AllowlistKeyword = Schema.Literals(['self', '*']);

class ContentSecurity extends Schema.Opaque<ContentSecurity>()(
    Schema.Struct({
        ...Struct.Record(
            ['default-src', 'script-src', 'script-src-elem', 'script-src-attr', 'style-src', 'style-src-elem', 'style-src-attr', 'img-src', 'font-src', 'connect-src', 'media-src', 'object-src', 'frame-src', 'child-src', 'worker-src', 'manifest-src', 'base-uri', 'form-action', 'frame-ancestors', 'trusted-types'],
            Sources,
        ),
        'require-trusted-types-for': Sources,
        sandbox: Schema.Union([Schema.Boolean, Schema.Array(Schema.String.check(Schema.isPattern(/^[a-z-]+$/u)))]).pipe(Schema.optionalKey),
        'upgrade-insecure-requests': Schema.Boolean.pipe(Schema.optionalKey),
        'report-to': Schema.String.check(Schema.isPattern(/^[A-Za-z0-9_!#$%&'*+.^`|~-]+$/u)).pipe(Schema.optionalKey),
    }),
) {}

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
    permissionsPolicy: Schema.Record(DictionaryKey, Schema.Array(Schema.Union([AllowlistKeyword, Schema.TemplateLiteral([Schema.Literals(['https', 'http']), '://', Schema.String])]))).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
    reportingEndpoints: Schema.Record(DictionaryKey, Schema.URLFromString).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
    contentSecurity: Schema.optionalKey(ContentSecurity),
    contentSecurityReportOnly: Schema.optionalKey(ContentSecurity),
    nonceStyles: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
}) {
    // --- [RESPONSES]

    static readonly withNoStore = HttpServerResponse.setHeader('Cache-Control', Schema.encodeSync(CacheControl)(CacheControl.noStore));

    static readonly withClearSiteData = HttpServerResponse.setHeader('Clear-Site-Data', '"cookies", "storage", "cache"');

    static readonly mergeContentSecurity = (base: ContentSecurity, overrides: ContentSecurity): ContentSecurity => ({
        ...base,
        ...Record.fromIterableWith(Struct.keys(overrides), (directive) => [directive, Predicate.isObjectKeyword(base[directive]) && Predicate.isObjectKeyword(overrides[directive]) ? sources(base[directive], overrides[directive]) : overrides[directive]]),
    });

    static readonly #nonce = SecureRandom.SecureRandom.use(({ randomBytes }) => randomBytes(16)).pipe(Effect.map((bytes) => Nonce.make(Base64.encode(bytes))));

    static readonly #serialize = (directives: ContentSecurity, nonces: Nonces): string => {
        const issued = {
            ...directives,
            ...Record.fromEntries(
                Record.toEntries(nonceTargets).flatMap(([kind, { primary, candidates }]) =>
                    Option.match(nonces[kind], {
                        onNone: () => [],
                        onSome: (nonce) =>
                            Array.match(
                                candidates.filter((directive) => directives[directive] !== undefined),
                                { onEmpty: () => candidates.slice(-1), onNonEmpty: Function.identity },
                            ).map((directive) => [directive, sources(directives[directive] ?? directives[primary] ?? directives['default-src'] ?? [], [`'nonce-${nonce}'`])] as const),
                    }),
                ),
            ),
        };
        return Struct.keys(issued)
            .flatMap((directive) =>
                Match.value(issued[directive]).pipe(
                    Match.when(true, () => directive),
                    Match.whenOr(false, undefined, () => []),
                    Match.when(Match.string, (group) => `${directive} ${group}`),
                    Match.orElse((tokens) =>
                        Array.match(sources(tokens, []), {
                            onEmpty: () =>
                                Match.value(directive).pipe(
                                    Match.when('sandbox', () => directive),
                                    Match.when('require-trusted-types-for', () => []),
                                    Match.orElse(() => `${directive} 'none'`),
                                ),
                            onNonEmpty: (listed) => `${directive} ${listed.join(' ')}`,
                        }),
                    ),
                ),
            )
            .join('; ');
    };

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

    static readonly #unissued: Nonces = { script: Option.none(), style: Option.none() };

    static readonly #scheme = (request: Option.Option<HttpServerRequest.HttpServerRequest>) =>
        request.pipe(
            Option.flatMap(HttpServerRequest.toURL),
            Option.exists(({ protocol }) => protocol === 'https:'),
        )
            ? 'https'
            : 'http';

    // --- [OPERATIONS]

    headers(scheme: NonNullable<HttpServerRequest.HttpServerRequest['protocol']>, nonces: Nonces = ResponsePolicy.#unissued): Record.ReadonlyRecord<string, string> {
        return {
            ...this.#headers[scheme],
            ...Record.getSomes(Record.map(contentSecurityHeaders, (field) => Option.map(Option.fromUndefinedOr(this[field]), (directives) => ResponsePolicy.#serialize(directives, nonces)))),
        };
    }

    issue(): Effect.Effect<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly nonces: Nonces }, never, SecureRandom.SecureRandom> {
        return Effect.gen({ self: this }, function* () {
            const request = yield* Effect.serviceOption(HttpServerRequest.HttpServerRequest);
            const script = yield* Record.some(contentSecurityHeaders, (field) => this[field] !== undefined) ? Effect.asSome(ResponsePolicy.#nonce) : Effect.succeedNone;
            const nonces = { script, style: Option.filter(script, () => this.nonceStyles) };
            return { headers: this.headers(ResponsePolicy.#scheme(request), nonces), nonces };
        });
    }

    middleware() {
        return HttpMiddleware.make(HttpEffect.withPreResponseHandler((request, response) => Effect.succeed(response.pipe(HttpServerResponse.setHeaders(Record.filter(this.headers(ResponsePolicy.#scheme(Option.some(request))), (_, name) => !Headers.has(response.headers, name)))))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sources = (base: readonly string[], extra: readonly string[]): readonly string[] => (Array.isReadonlyArrayNonEmpty(extra) && extra.every((token) => String.toLowerCase(token) === "'none'") ? [] : Array.dedupe([...base, ...extra]).filter((token) => String.toLowerCase(token) !== "'none'"));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ResponsePolicy };
