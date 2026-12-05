import { Array, Effect, Option, Predicate, Record, String } from 'effect';
import { Headers, HttpMiddleware, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HttpApiError } from 'effect/http-api';
import { serializeDictionary, Token } from 'structured-headers';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type SourceDirective =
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
    | 'require-trusted-types-for';
type ContentSecurityPolicy = Partial<Record.ReadonlyRecord<SourceDirective, readonly string[]>> & {
    readonly 'upgrade-insecure-requests'?: boolean;
    readonly sandbox?: boolean | readonly string[];
    readonly 'report-to'?: string;
};
type SecurityHeadersOptions = Readonly<{
    frameOptions?: 'DENY' | 'SAMEORIGIN' | false;
    referrerPolicy?: 'no-referrer' | 'no-referrer-when-downgrade' | 'origin' | 'origin-when-cross-origin' | 'same-origin' | 'strict-origin' | 'strict-origin-when-cross-origin' | 'unsafe-url' | false;
    coop?: 'same-origin' | 'same-origin-allow-popups' | 'unsafe-none' | false;
    corp?: 'same-origin' | 'same-site' | 'cross-origin' | false;
    coep?: 'require-corp' | 'credentialless' | 'unsafe-none' | false;
    originAgentCluster?: boolean;
    hsts?: { readonly maxAge: number; readonly includeSubDomains?: boolean; readonly preload?: boolean } | false;
    permissionsPolicy?: Record.ReadonlyRecord<string, readonly ('self' | '*' | `https://${string}` | `http://${string}`)[]>;
    reportingEndpoints?: Record.ReadonlyRecord<string, string>;
}>;
type CrossOriginProtectionOptions = Readonly<{
    trustedOrigins?: readonly string[];
    allowSameSite?: boolean;
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCE_TOKEN = /^[[\u0021-\u007E]--[;,]]+$/v;
const REPORT_GROUP = /^[A-Za-z0-9_!#$%&'*+.^`|~-]+$/u;
const SAFE_METHODS: ReadonlySet<string> = new Set(['GET', 'HEAD', 'OPTIONS', 'TRACE']);
const NONE_KEYWORD = "'none'";
const DEFAULT_SECURITY_HEADERS = {
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'strict-origin-when-cross-origin',
    'Origin-Agent-Cluster': '?1',
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isNoneToken = (token: string) => String.toLowerCase(token) === NONE_KEYWORD;
const validateSourceTokens = (directive: string, tokens: readonly string[]): Effect.Effect<readonly string[], HostingError> => Effect.forEach(tokens, (token) => (SOURCE_TOKEN.test(token) ? Effect.succeed(token) : HostingError.of({ _tag: 'InvalidPolicy', directive }, `CSP token "${token}"`)()));
const mergeSourceLists = (base: readonly string[], extra: readonly string[]): readonly string[] => {
    const merged = Array.dedupe([...base, ...extra]);
    if (merged.length === 0) {
        return [NONE_KEYWORD];
    }
    const active = merged.filter((token) => !isNoneToken(token));
    return active.length > 0 ? active : [NONE_KEYWORD];
};
const isStringList = (value: unknown): value is readonly string[] => globalThis.Array.isArray(value);
const mergeCsp = (base: ContentSecurityPolicy, overrides: ContentSecurityPolicy = {}): ContentSecurityPolicy => {
    const directives: Record<string, readonly string[] | boolean | string> = { ...base };
    for (const [key, value] of Object.entries(overrides)) {
        const existing = directives[key];
        directives[key] = isStringList(value) && isStringList(existing) ? mergeSourceLists(existing, value) : value;
    }
    return directives;
};
const serializeCsp = Effect.fnUntraced(function* (policy: ContentSecurityPolicy, { scriptNonce, styleNonce }: { readonly scriptNonce?: string; readonly styleNonce?: string } = {}) {
    const effective = { ...policy };
    if (scriptNonce !== undefined) {
        const inherited = effective['script-src'] ?? effective['default-src'] ?? [];
        effective['script-src'] = mergeSourceLists(inherited, [`'nonce-${scriptNonce}'`]);
    }
    if (styleNonce !== undefined) {
        const inherited = effective['style-src'] ?? effective['default-src'] ?? [];
        effective['style-src'] = mergeSourceLists(inherited, [`'nonce-${styleNonce}'`]);
    }
    const parts = yield* Effect.forEach(Object.entries(effective), ([directive, value]) => {
        if (value === false) {
            return Effect.succeedNone;
        }
        if (value === true) {
            return Effect.succeedSome(directive);
        }
        if (Predicate.isString(value)) {
            return REPORT_GROUP.test(value) ? Effect.succeedSome(`${directive} ${value}`) : HostingError.of({ _tag: 'InvalidPolicy', directive }, `CSP value "${value}"`)();
        }
        return Effect.map(validateSourceTokens(directive, value), (tokens) => {
            const normalized = directive === 'sandbox' ? Array.dedupe(tokens) : mergeSourceLists(tokens, []);
            return Option.some(normalized.length === 0 ? directive : `${directive} ${normalized.join(' ')}`);
        });
    });
    return Array.getSomes(parts).join('; ');
});
const serializePermissionsPolicy = (policy: NonNullable<SecurityHeadersOptions['permissionsPolicy']>): string =>
    serializeDictionary(new Map(Record.toEntries(policy).map(([feature, allowlist]) => [feature, [allowlist.map((entry): [string | Token, Map<string, never>] => [entry === 'self' || entry === '*' ? new Token(entry) : entry, new Map<string, never>()]), new Map<string, never>()]])));
const serializeReportingEndpoints = (endpoints: NonNullable<SecurityHeadersOptions['reportingEndpoints']>): string => serializeDictionary(new Map(Record.toEntries(endpoints).map(([name, url]) => [name, [url, new Map<string, never>()]])));
const buildSecurityHeaders = (options: SecurityHeadersOptions = {}, isHttps = false): Record.ReadonlyRecord<string, string> => {
    const { frameOptions = 'DENY', referrerPolicy = DEFAULT_SECURITY_HEADERS['Referrer-Policy'], coop = false, corp = false, coep = false, originAgentCluster = true, hsts = false, permissionsPolicy, reportingEndpoints } = options;
    return {
        'X-Content-Type-Options': DEFAULT_SECURITY_HEADERS['X-Content-Type-Options'],
        ...(referrerPolicy === false ? {} : { 'Referrer-Policy': referrerPolicy }),
        ...(originAgentCluster ? { 'Origin-Agent-Cluster': DEFAULT_SECURITY_HEADERS['Origin-Agent-Cluster'] } : {}),
        ...(frameOptions === false ? {} : { 'X-Frame-Options': frameOptions }),
        ...(coop === false ? {} : { 'Cross-Origin-Opener-Policy': coop }),
        ...(corp === false ? {} : { 'Cross-Origin-Resource-Policy': corp }),
        ...(coep === false ? {} : { 'Cross-Origin-Embedder-Policy': coep }),
        ...(isHttps && hsts !== false ? { 'Strict-Transport-Security': [`max-age=${hsts.maxAge}`, ...(hsts.includeSubDomains === true ? ['includeSubDomains'] : []), ...(hsts.preload === true ? ['preload'] : [])].join('; ') } : {}),
        ...(permissionsPolicy !== undefined && !Record.isEmptyRecord(permissionsPolicy) ? { 'Permissions-Policy': serializePermissionsPolicy(permissionsPolicy) } : {}),
        ...(reportingEndpoints !== undefined && !Record.isEmptyRecord(reportingEndpoints) ? { 'Reporting-Endpoints': serializeReportingEndpoints(reportingEndpoints) } : {}),
    };
};
const isHttpsRequest = (request: HttpServerRequest.HttpServerRequest): boolean => Option.exists(HttpServerRequest.toURL(request), ({ protocol }) => protocol === 'https:') || Headers.get(request.headers, 'x-forwarded-proto').pipe(Option.exists((proto) => String.toLowerCase(proto) === 'https'));
const headersMiddleware = (options: SecurityHeadersOptions = {}) =>
    HttpMiddleware.make((app) =>
        Effect.gen(function* () {
            const request = yield* HttpServerRequest.HttpServerRequest;
            const response = yield* app;
            const defaults = buildSecurityHeaders(options, isHttpsRequest(request));
            const missing = Record.filter(defaults, (_, name) => !Headers.has(response.headers, name));
            return Record.isEmptyRecord(missing) ? response : HttpServerResponse.setHeaders(response, missing);
        }),
    );
const crossOriginProtection = (options: CrossOriginProtectionOptions = {}) => {
    const trusted = new Set(options.trustedOrigins);
    const allowSameSite = options.allowSameSite === true;
    return Effect.gen(function* () {
        const request = yield* HttpServerRequest.HttpServerRequest;
        if (SAFE_METHODS.has(request.method)) {
            return;
        }
        const site = request.headers['sec-fetch-site'];
        if (site !== undefined) {
            if (site === 'same-origin' || site === 'none' || (allowSameSite && site === 'same-site')) {
                return;
            }
            const { origin } = request.headers;
            if (origin !== undefined && trusted.has(origin)) {
                return;
            }
            return yield* HttpApiError.Forbidden.make();
        }
        const { origin } = request.headers;
        if (origin === undefined) {
            return;
        }
        if (trusted.has(origin)) {
            return;
        }
        const parsedOrigin = URL.parse(origin);
        const host = request.headers['x-forwarded-host'] ?? request.headers['host'];
        if (parsedOrigin !== null && host !== undefined && parsedOrigin.host === host) {
            return;
        }
        return yield* HttpApiError.Forbidden.make();
    });
};
const noStore = HttpServerResponse.setHeader('Cache-Control', 'private, no-store');
const clearSiteData = HttpServerResponse.setHeader('Clear-Site-Data', '"cookies", "storage", "cache"');

// --- [COMPOSITION] ---------------------------------------------------------------------

const Security = {
    csp: { merge: mergeCsp, serialize: serializeCsp },
    buildHeaders: buildSecurityHeaders,
    headers: headersMiddleware,
    crossOriginProtection,
    noStore,
    clearSiteData,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Security };
