import { Array, Effect, Function, Match, Option, Predicate, Record, Result, Schema, String } from 'effect';
import { Headers, HttpEffect, HttpMiddleware, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { serializeDictionary, Token } from 'structured-headers';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type DirectiveValue = readonly string[] | boolean | string | undefined;
type ContentSecurityPolicy = Partial<
    Record.ReadonlyRecord<
        | 'default-src'
        | 'script-src'
        | 'script-src-elem'
        | 'script-src-attr'
        | 'style-src'
        | 'style-src-elem'
        | 'style-src-attr'
        | 'img-src'
        | 'font-src'
        | 'connect-src'
        | 'media-src'
        | 'object-src'
        | 'frame-src'
        | 'child-src'
        | 'worker-src'
        | 'manifest-src'
        | 'base-uri'
        | 'form-action'
        | 'frame-ancestors'
        | 'trusted-types'
        | 'require-trusted-types-for',
        readonly string[]
    >
> & {
    readonly 'upgrade-insecure-requests'?: boolean;
    readonly sandbox?: boolean | readonly string[];
    readonly 'report-to'?: string;
};

// --- [MODELS] --------------------------------------------------------------------------

const SourceToken = Schema.String.check(Schema.isPattern(/^[[\u0021-\u007E]--[;,]]+$/v));
const ReportGroup = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9_!#$%&'*+.^`|~-]+$/u)).pipe(Schema.brand('ReportGroup'));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CSP]

const NONCE_VALUE = /^[A-Za-z0-9+/_-]+={0,2}$/u;
const NONE_KEYWORD = "'none'";
const isNoneToken = (token: string) => String.toLowerCase(token) === NONE_KEYWORD;
const isStringList = (value: DirectiveValue): value is readonly string[] => Array.isArray(value);
const mergeSourceLists = (base: readonly string[], extra: readonly string[]): readonly string[] => {
    const active = extra.length > 0 && extra.every(isNoneToken) ? [] : Array.dedupe([...base, ...extra]).filter(Predicate.not(isNoneToken));
    return active.length > 0 ? active : [NONE_KEYWORD];
};
const merge = (base: ContentSecurityPolicy, overrides: ContentSecurityPolicy = {}): ContentSecurityPolicy => {
    const baseDirectives: Record.ReadonlyRecord<string, DirectiveValue> = base;
    const overrideDirectives: Record.ReadonlyRecord<string, DirectiveValue> = overrides;
    return {
        ...base,
        ...Record.map(overrideDirectives, (value, key) => {
            const existing = baseDirectives[key];
            if (isStringList(value) && isStringList(existing)) {
                return key === 'sandbox' ? Array.dedupe([...existing, ...value]) : mergeSourceLists(existing, value);
            }
            return value;
        }),
    };
};
const applyNonce = (policy: Record.ReadonlyRecord<string, DirectiveValue>, primary: 'script-src' | 'style-src', nonce: string): Result.Result<Record.ReadonlyRecord<string, DirectiveValue>, HostingError> => {
    if (!NONCE_VALUE.test(nonce)) {
        return Result.fail(HostingError.of({ _tag: 'Invalid' }, `${primary} ${nonce}`)());
    }
    const elem = `${primary}-elem` as const;
    const token = `'nonce-${nonce}'`;
    const elemValues = policy[elem];
    const primaryValues = policy[primary];
    const fallbackValues = policy['default-src'];
    const fallback = isStringList(fallbackValues) ? fallbackValues : [];
    const inherited = isStringList(primaryValues) ? primaryValues : fallback;
    if (primary === 'style-src') {
        const base = isStringList(elemValues) ? elemValues : inherited;
        return Result.succeed({ ...policy, [elem]: mergeSourceLists(base, [token]) });
    }
    return Result.succeed({
        ...policy,
        ...(isStringList(elemValues) ? { [elem]: mergeSourceLists(elemValues, [token]) } : {}),
        ...(isStringList(primaryValues) || !isStringList(elemValues) ? { [primary]: mergeSourceLists(inherited, [token]) } : {}),
    });
};
const serialize = (policy: ContentSecurityPolicy, { scriptNonce, styleNonce }: { readonly scriptNonce?: string | undefined; readonly styleNonce?: string | undefined } = {}): Result.Result<string, HostingError> =>
    Result.gen(function* () {
        const withScript: Record.ReadonlyRecord<string, DirectiveValue> = scriptNonce === undefined ? policy : yield* applyNonce(policy, 'script-src', scriptNonce);
        const effective = styleNonce === undefined ? withScript : yield* applyNonce(withScript, 'style-src', styleNonce);
        const parts = yield* Result.all(
            Record.collect(effective, (directive, value): Result.Result<string | undefined, HostingError> =>
                Match.value(value).pipe(
                    Match.when(true, () => Result.succeed(directive)),
                    Match.when(Schema.is(ReportGroup), (group) => Result.succeed(`${directive} ${group}`)),
                    Match.when(Predicate.isString, (group) => Result.fail(HostingError.of({ _tag: 'Invalid' }, `${directive} ${group}`)())),
                    Match.when(isStringList, (tokens) =>
                        Option.match(Array.findFirst(tokens, Predicate.not(Schema.is(SourceToken))), {
                            onSome: (token) => Result.fail(HostingError.of({ _tag: 'Invalid' }, `${directive} ${token}`)()),
                            onNone: () =>
                                Result.succeed(
                                    Array.match(tokens, {
                                        onEmpty: () => Match.value(directive).pipe(Match.when('sandbox', Function.constant(directive)), Match.when('require-trusted-types-for', Function.constUndefined), Match.orElse(Function.constant(`${directive} ${NONE_KEYWORD}`))),
                                        onNonEmpty: (listed) => `${directive} ${mergeSourceLists(listed, []).join(' ')}`,
                                    }),
                                ),
                        }),
                    ),
                    Match.orElse(() => Result.succeed(undefined)),
                ),
            ),
        );
        return parts.filter(Predicate.isNotUndefined).join('; ');
    });

// --- [HEADERS]

const EMPTY_PARAMS = new Map<string, never>();
const serializeStructuredHeader = (directive: string, dictionary: Parameters<typeof serializeDictionary>[0]): Result.Result<string, HostingError> => Result.try({ try: () => serializeDictionary(dictionary), catch: HostingError.of({ _tag: 'Invalid' }, directive) });
const buildHeaders = (
    options: {
        readonly frameOptions?: 'DENY' | 'SAMEORIGIN' | false;
        readonly referrerPolicy?: 'no-referrer' | 'no-referrer-when-downgrade' | 'origin' | 'origin-when-cross-origin' | 'same-origin' | 'strict-origin' | 'strict-origin-when-cross-origin' | 'unsafe-url' | false;
        readonly coop?: 'same-origin' | 'same-origin-allow-popups' | 'unsafe-none' | false;
        readonly corp?: 'same-origin' | 'same-site' | 'cross-origin' | false;
        readonly coep?: 'require-corp' | 'credentialless' | 'unsafe-none' | false;
        readonly originAgentCluster?: boolean;
        readonly hsts?: { readonly maxAge: number; readonly includeSubDomains?: boolean; readonly preload?: boolean } | false;
        readonly permissionsPolicy?: Record.ReadonlyRecord<string, readonly ('self' | '*' | `https://${string}` | `http://${string}`)[]>;
        readonly reportingEndpoints?: Record.ReadonlyRecord<string, string>;
    } = {},
    isHttps = false,
): Result.Result<Record.ReadonlyRecord<string, string>, HostingError> =>
    Result.gen(function* () {
        const { frameOptions = 'DENY', referrerPolicy = 'strict-origin-when-cross-origin', coop = false, corp = false, coep = false, originAgentCluster = true, hsts = false, permissionsPolicy, reportingEndpoints } = options;
        if (hsts !== false && (!Number.isSafeInteger(hsts.maxAge) || hsts.maxAge < 0)) {
            return yield* Result.fail(HostingError.of({ _tag: 'Invalid' }, `Strict-Transport-Security ${hsts.maxAge}`)());
        }
        const permissionsHeader =
            permissionsPolicy !== undefined && !Record.isEmptyRecord(permissionsPolicy)
                ? yield* serializeStructuredHeader(
                      'Permissions-Policy',
                      Record.map(permissionsPolicy, (allowlist) => [allowlist.map((entry): [string | Token, Map<string, never>] => [entry === 'self' || entry === '*' ? new Token(entry) : entry, EMPTY_PARAMS]), EMPTY_PARAMS]),
                  )
                : undefined;
        const reportingHeader = reportingEndpoints !== undefined && !Record.isEmptyRecord(reportingEndpoints) ? yield* serializeStructuredHeader('Reporting-Endpoints', reportingEndpoints) : undefined;
        return {
            'X-Content-Type-Options': 'nosniff',
            ...(referrerPolicy === false ? {} : { 'Referrer-Policy': referrerPolicy }),
            ...(originAgentCluster ? { 'Origin-Agent-Cluster': '?1' } : {}),
            ...(frameOptions === false ? {} : { 'X-Frame-Options': frameOptions }),
            ...(coop === false ? {} : { 'Cross-Origin-Opener-Policy': coop }),
            ...(corp === false ? {} : { 'Cross-Origin-Resource-Policy': corp }),
            ...(coep === false ? {} : { 'Cross-Origin-Embedder-Policy': coep }),
            ...(isHttps && hsts !== false ? { 'Strict-Transport-Security': [`max-age=${hsts.maxAge}`, ...(hsts.includeSubDomains === true ? ['includeSubDomains'] : []), ...(hsts.preload === true ? ['preload'] : [])].join('; ') } : {}),
            ...(permissionsHeader === undefined ? {} : { 'Permissions-Policy': permissionsHeader }),
            ...(reportingHeader === undefined ? {} : { 'Reporting-Endpoints': reportingHeader }),
        };
    });
const isHttpsRequest = (request: HttpServerRequest.HttpServerRequest): boolean => request.protocol === 'https' || (request.protocol === undefined && Option.exists(HttpServerRequest.toURL(request), ({ protocol }) => protocol === 'https:'));
const headers = (options: Parameters<typeof buildHeaders>[0] = {}) => {
    const httpDefaults = Result.getOrThrow(buildHeaders(options, false));
    const httpsDefaults = Result.getOrThrow(buildHeaders(options, true));
    return HttpMiddleware.make(
        HttpEffect.withPreResponseHandler((request, response) => {
            const missing = Record.filter(isHttpsRequest(request) ? httpsDefaults : httpDefaults, (_, name) => !Headers.has(response.headers, name));
            return Effect.succeed(Record.isEmptyRecord(missing) ? response : HttpServerResponse.setHeaders(response, missing));
        }),
    );
};

// --- [CROSS_ORIGIN]

const SAFE_METHODS: ReadonlySet<string> = new Set(['GET', 'HEAD', 'OPTIONS', 'TRACE']);
const canonicalOrigin = (value: string): string | undefined => {
    const parsed = URL.parse(value);
    return parsed === null || parsed.origin === 'null' ? undefined : parsed.origin;
};
const crossOriginProtection = (options: { readonly trustedOrigins?: readonly string[]; readonly allowSameSite?: boolean } = {}) => {
    const trusted = new Set(Array.filterMap(options.trustedOrigins ?? [], (value) => Result.fromNullishOr(canonicalOrigin(value), Function.constVoid)));
    const allowSameSite = options.allowSameSite === true;
    return HttpServerRequest.HttpServerRequest.pipe(
        Effect.filterOrFail(
            (request) => {
                const { origin, host, 'sec-fetch-site': site } = request.headers;
                const parsedOrigin = origin === undefined ? undefined : canonicalOrigin(origin);
                const target = host === undefined ? canonicalOrigin(request.originalUrl) : canonicalOrigin(`${isHttpsRequest(request) ? 'https' : 'http'}://${host}`);
                return SAFE_METHODS.has(request.method) || (parsedOrigin !== undefined && trusted.has(parsedOrigin)) || site === 'same-origin' || site === 'none' || (allowSameSite && site === 'same-site') || (site === undefined && (origin === undefined || (parsedOrigin !== undefined && parsedOrigin === target)));
            },
            () => HttpApiError.Forbidden.make(),
        ),
        Effect.asVoid,
    );
};

// --- [RESPONSES]

const noStore = HttpServerResponse.setHeader('Cache-Control', 'private, no-store');
const clearSiteData = HttpServerResponse.setHeader('Clear-Site-Data', '"cookies", "storage", "cache"');

// --- [COMPOSITION] ---------------------------------------------------------------------

const Security = {
    csp: { merge, serialize },
    buildHeaders,
    isHttpsRequest,
    headers,
    crossOriginProtection,
    noStore,
    clearSiteData,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Security };
