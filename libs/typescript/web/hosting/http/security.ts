import { Array, Effect, Function, Option, Predicate, Record, Result, String } from 'effect';
import { Headers, HttpEffect, HttpMiddleware, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { serializeDictionary, Token } from 'structured-headers';
import { HostingError } from '#/error';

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
interface SecurityHeadersOptions {
    readonly frameOptions?: 'DENY' | 'SAMEORIGIN' | false;
    readonly referrerPolicy?: 'no-referrer' | 'no-referrer-when-downgrade' | 'origin' | 'origin-when-cross-origin' | 'same-origin' | 'strict-origin' | 'strict-origin-when-cross-origin' | 'unsafe-url' | false;
    readonly coop?: 'same-origin' | 'same-origin-allow-popups' | 'unsafe-none' | false;
    readonly corp?: 'same-origin' | 'same-site' | 'cross-origin' | false;
    readonly coep?: 'require-corp' | 'credentialless' | 'unsafe-none' | false;
    readonly originAgentCluster?: boolean;
    readonly hsts?: { readonly maxAge: number; readonly includeSubDomains?: boolean; readonly preload?: boolean } | false;
    readonly permissionsPolicy?: Record.ReadonlyRecord<string, readonly ('self' | '*' | `https://${string}` | `http://${string}`)[]>;
    readonly reportingEndpoints?: Record.ReadonlyRecord<string, string>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CSP]

const SOURCE_TOKEN = /^[[\u0021-\u007E]--[;,]]+$/v;
const NONCE_VALUE = /^[A-Za-z0-9+/_-]+={0,2}$/u;
const REPORT_GROUP = /^[A-Za-z0-9_!#$%&'*+.^`|~-]+$/u;
const NONE_KEYWORD = "'none'";
const isNoneToken = (token: string) => String.toLowerCase(token) === NONE_KEYWORD;
const isStringList = (value: DirectiveValue): value is readonly string[] => Array.isArray(value);
const mergeSourceLists = (base: readonly string[], extra: readonly string[]): readonly string[] => {
    if (extra.length > 0 && extra.every(isNoneToken)) {
        return [NONE_KEYWORD];
    }
    const merged = Array.dedupe([...base, ...extra]);
    const active = merged.filter((token) => !isNoneToken(token));
    return active.length > 0 ? active : [NONE_KEYWORD];
};
const mergeCsp = (base: ContentSecurityPolicy, overrides: ContentSecurityPolicy = {}): ContentSecurityPolicy => {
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
        return Result.fail(HostingError.of({ _tag: 'InvalidPolicy', directive: primary }, nonce)());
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
const serializeDirective = (directive: string, value: DirectiveValue): Result.Result<string | undefined, HostingError> => {
    if (value === undefined || value === false) {
        return Result.succeed(undefined);
    }
    if (value === true) {
        return Result.succeed(directive);
    }
    if (Predicate.isString(value)) {
        return REPORT_GROUP.test(value) ? Result.succeed(`${directive} ${value}`) : Result.fail(HostingError.of({ _tag: 'InvalidPolicy', directive }, value)());
    }
    const invalid = value.find((token) => !SOURCE_TOKEN.test(token));
    if (invalid !== undefined) {
        return Result.fail(HostingError.of({ _tag: 'InvalidPolicy', directive }, invalid)());
    }
    if (directive === 'sandbox' || directive === 'require-trusted-types-for') {
        const deduped = Array.dedupe(value);
        if (deduped.length === 0) {
            return Result.succeed(directive === 'sandbox' ? directive : undefined);
        }
        return Result.succeed(`${directive} ${deduped.join(' ')}`);
    }
    return Result.succeed(`${directive} ${mergeSourceLists(value, []).join(' ')}`);
};
const serializeCsp = (policy: ContentSecurityPolicy, { scriptNonce, styleNonce }: { readonly scriptNonce?: string; readonly styleNonce?: string } = {}): Result.Result<string, HostingError> =>
    Result.gen(function* () {
        const withScript: Record.ReadonlyRecord<string, DirectiveValue> = scriptNonce === undefined ? policy : yield* applyNonce(policy, 'script-src', scriptNonce);
        const effective = styleNonce === undefined ? withScript : yield* applyNonce(withScript, 'style-src', styleNonce);
        const parts = yield* Result.all(Record.collect(effective, serializeDirective));
        return parts.filter(Predicate.isNotUndefined).join('; ');
    });

// --- [HEADERS]

const EMPTY_PARAMS = new Map<string, never>();
const toPermissionsItem = (entry: string): [string | Token, Map<string, never>] => [entry === 'self' || entry === '*' ? new Token(entry) : entry, EMPTY_PARAMS];
const serializeStructuredHeader = (directive: string, serialize: () => string): Result.Result<string, HostingError> => Result.try({ try: serialize, catch: HostingError.of({ _tag: 'InvalidPolicy', directive }, directive) });
const buildSecurityHeaders = (options: SecurityHeadersOptions = {}, isHttps = false): Result.Result<Record.ReadonlyRecord<string, string>, HostingError> =>
    Result.gen(function* () {
        const { frameOptions = 'DENY', referrerPolicy = 'strict-origin-when-cross-origin', coop = false, corp = false, coep = false, originAgentCluster = true, hsts = false, permissionsPolicy, reportingEndpoints } = options;
        if (hsts !== false && (!Number.isSafeInteger(hsts.maxAge) || hsts.maxAge < 0)) {
            return yield* Result.fail(HostingError.of({ _tag: 'InvalidPolicy', directive: 'Strict-Transport-Security' }, `${hsts.maxAge}`)());
        }
        const permissionsHeader = permissionsPolicy !== undefined && !Record.isEmptyRecord(permissionsPolicy) ? yield* serializeStructuredHeader('Permissions-Policy', () => serializeDictionary(Record.map(permissionsPolicy, (allowlist) => [allowlist.map(toPermissionsItem), EMPTY_PARAMS]))) : undefined;
        const reportingHeader = reportingEndpoints !== undefined && !Record.isEmptyRecord(reportingEndpoints) ? yield* serializeStructuredHeader('Reporting-Endpoints', () => serializeDictionary(reportingEndpoints)) : undefined;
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
const headersMiddleware = (options: SecurityHeadersOptions = {}) => {
    const httpDefaults = Result.getOrThrow(buildSecurityHeaders(options, false));
    const httpsDefaults = Result.getOrThrow(buildSecurityHeaders(options, true));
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
    return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => {
        const { origin, host, 'sec-fetch-site': site } = request.headers;
        const parsedOrigin = origin === undefined ? undefined : canonicalOrigin(origin);
        const scheme = isHttpsRequest(request) ? 'https' : 'http';
        const target = host === undefined ? canonicalOrigin(request.originalUrl) : canonicalOrigin(`${scheme}://${host}`);
        const sameSiteAllowed = site === 'same-origin' || site === 'none' || (allowSameSite && site === 'same-site');
        const fallbackAllowed = site === undefined && (origin === undefined || (parsedOrigin !== undefined && parsedOrigin === target));
        const allowed = SAFE_METHODS.has(request.method) || (parsedOrigin !== undefined && trusted.has(parsedOrigin)) || sameSiteAllowed || fallbackAllowed;
        return allowed ? Effect.void : HttpApiError.Forbidden.make();
    });
};

// --- [RESPONSES]

const noStore = HttpServerResponse.setHeader('Cache-Control', 'private, no-store');
const clearSiteData = HttpServerResponse.setHeader('Clear-Site-Data', '"cookies", "storage", "cache"');

// --- [COMPOSITION] ---------------------------------------------------------------------

const Security = {
    csp: { merge: mergeCsp, serialize: serializeCsp },
    buildHeaders: buildSecurityHeaders,
    isHttpsRequest,
    headers: headersMiddleware,
    crossOriginProtection,
    noStore,
    clearSiteData,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Security };
export type { SecurityHeadersOptions };
