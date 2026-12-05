import { Array, Effect, Option, Predicate, Record, String } from 'effect';
import { Headers, HttpEffect, HttpMiddleware, HttpServerRequest, HttpServerResponse } from 'effect/http';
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
type DirectiveValue = readonly string[] | boolean | string | undefined;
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
const NONCE_VALUE = /^[A-Za-z0-9+/_-]+={0,2}$/u;
const REPORT_GROUP = /^[A-Za-z0-9_!#$%&'*+.^`|~-]+$/u;
const SAFE_METHODS: ReadonlySet<string> = new Set(['GET', 'HEAD', 'OPTIONS', 'TRACE']);
const NONE_KEYWORD = "'none'";

// --- [OPERATIONS] ----------------------------------------------------------------------

const isNoneToken = (token: string) => String.toLowerCase(token) === NONE_KEYWORD;
const isStringList = (value: DirectiveValue): value is readonly string[] => globalThis.Array.isArray(value);
const validateSourceTokens = (directive: string, tokens: readonly string[]): Effect.Effect<readonly string[], HostingError> => Effect.forEach(tokens, (token) => (SOURCE_TOKEN.test(token) ? Effect.succeed(token) : HostingError.of({ _tag: 'InvalidPolicy', directive }, token)()));
const mergeSourceLists = (base: readonly string[], extra: readonly string[]): readonly string[] => {
    if (extra.length > 0 && extra.every(isNoneToken)) {
        return [NONE_KEYWORD];
    }
    const merged = Array.dedupe([...base, ...extra]);
    if (merged.length === 0) {
        return [NONE_KEYWORD];
    }
    const active = merged.filter((token) => !isNoneToken(token));
    return active.length > 0 ? active : [NONE_KEYWORD];
};
const mergeCsp = (base: ContentSecurityPolicy, overrides: ContentSecurityPolicy = {}): ContentSecurityPolicy => ({
    ...base,
    ...Record.map(overrides as Record.ReadonlyRecord<string, DirectiveValue>, (value, key) => {
        const existing = (base as Record.ReadonlyRecord<string, DirectiveValue>)[key];
        if (isStringList(value) && isStringList(existing)) {
            return key === 'sandbox' ? Array.dedupe([...existing, ...value]) : mergeSourceLists(existing, value);
        }
        return value;
    }),
});
const applyNonce = (policy: Record.ReadonlyRecord<string, DirectiveValue>, primary: 'script-src' | 'style-src', elem: 'script-src-elem' | 'style-src-elem', nonce: string): Effect.Effect<Record.ReadonlyRecord<string, DirectiveValue>, HostingError> => {
    if (!NONCE_VALUE.test(nonce)) {
        return HostingError.of({ _tag: 'InvalidPolicy', directive: primary }, nonce)();
    }
    const token = `'nonce-${nonce}'`;
    const elemValues = policy[elem];
    const primaryValues = policy[primary];
    const fallbackValues = policy['default-src'];
    const fallback = isStringList(fallbackValues) ? fallbackValues : [];
    const inherited = isStringList(primaryValues) ? primaryValues : fallback;
    const nextElem = isStringList(elemValues) ? { [elem]: mergeSourceLists(elemValues, [token]) } : {};
    const nextPrimary = isStringList(primaryValues) || !isStringList(elemValues) ? { [primary]: mergeSourceLists(inherited, [token]) } : {};
    return Effect.succeed({ ...policy, ...nextElem, ...nextPrimary });
};
const serializeCsp = Effect.fnUntraced(function* (policy: ContentSecurityPolicy, { scriptNonce, styleNonce }: { readonly scriptNonce?: string; readonly styleNonce?: string } = {}) {
    const withScript = yield* scriptNonce === undefined ? Effect.succeed<Record.ReadonlyRecord<string, DirectiveValue>>(policy) : applyNonce(policy, 'script-src', 'script-src-elem', scriptNonce);
    const effective = yield* styleNonce === undefined ? Effect.succeed(withScript) : applyNonce(withScript, 'style-src', 'style-src-elem', styleNonce);
    const parts = yield* Effect.forEach(Object.entries(effective), ([directive, value]) => {
        if (value === undefined || value === false) {
            return Effect.succeedNone;
        }
        if (value === true) {
            return Effect.succeedSome(directive);
        }
        if (Predicate.isString(value)) {
            return REPORT_GROUP.test(value) ? Effect.succeedSome(`${directive} ${value}`) : HostingError.of({ _tag: 'InvalidPolicy', directive }, value)();
        }
        return Effect.map(validateSourceTokens(directive, value), (tokens) => {
            if (directive === 'sandbox') {
                const deduped = Array.dedupe(tokens);
                return Option.some(deduped.length === 0 ? directive : `${directive} ${deduped.join(' ')}`);
            }
            if (directive === 'require-trusted-types-for') {
                const deduped = Array.dedupe(tokens);
                return deduped.length === 0 ? Option.none() : Option.some(`${directive} ${deduped.join(' ')}`);
            }
            return Option.some(`${directive} ${mergeSourceLists(tokens, []).join(' ')}`);
        });
    });
    return Array.getSomes(parts).join('; ');
});
const serializeStructuredHeader = (directive: string, serialize: () => string): string => {
    try {
        return serialize();
    } catch (error) {
        throw HostingError.of({ _tag: 'InvalidPolicy', directive }, directive)(error);
    }
};
const buildSecurityHeaders = (options: SecurityHeadersOptions = {}, isHttps = false): Record.ReadonlyRecord<string, string> => {
    const { frameOptions = 'DENY', referrerPolicy = 'strict-origin-when-cross-origin', coop = false, corp = false, coep = false, originAgentCluster = true, hsts = false, permissionsPolicy, reportingEndpoints } = options;
    if (hsts !== false && (!Number.isSafeInteger(hsts.maxAge) || hsts.maxAge < 0)) {
        throw HostingError.of({ _tag: 'InvalidPolicy', directive: 'Strict-Transport-Security' }, `${hsts.maxAge}`)();
    }
    return {
        'X-Content-Type-Options': 'nosniff',
        ...(referrerPolicy === false ? {} : { 'Referrer-Policy': referrerPolicy }),
        ...(originAgentCluster ? { 'Origin-Agent-Cluster': '?1' } : {}),
        ...(frameOptions === false ? {} : { 'X-Frame-Options': frameOptions }),
        ...(coop === false ? {} : { 'Cross-Origin-Opener-Policy': coop }),
        ...(corp === false ? {} : { 'Cross-Origin-Resource-Policy': corp }),
        ...(coep === false ? {} : { 'Cross-Origin-Embedder-Policy': coep }),
        ...(isHttps && hsts !== false ? { 'Strict-Transport-Security': [`max-age=${hsts.maxAge}`, ...(hsts.includeSubDomains === true ? ['includeSubDomains'] : []), ...(hsts.preload === true ? ['preload'] : [])].join('; ') } : {}),
        ...(permissionsPolicy !== undefined && !Record.isEmptyRecord(permissionsPolicy)
            ? {
                  'Permissions-Policy': serializeStructuredHeader('Permissions-Policy', () =>
                      serializeDictionary(Record.map(permissionsPolicy, (allowlist) => [allowlist.map((entry): [string | Token, Map<string, never>] => [entry === 'self' || entry === '*' ? new Token(entry) : entry, new Map<string, never>()]), new Map<string, never>()])),
                  ),
              }
            : {}),
        ...(reportingEndpoints !== undefined && !Record.isEmptyRecord(reportingEndpoints)
            ? {
                  'Reporting-Endpoints': serializeStructuredHeader('Reporting-Endpoints', () => serializeDictionary(reportingEndpoints)),
              }
            : {}),
    };
};
const isHttpsRequest = (request: HttpServerRequest.HttpServerRequest): boolean => request.protocol === 'https' || (request.protocol === undefined && Option.exists(HttpServerRequest.toURL(request), ({ protocol }) => protocol === 'https:'));
const setMissingHeaders = (defaults: Record.ReadonlyRecord<string, string>) => (_request: HttpServerRequest.HttpServerRequest, response: HttpServerResponse.HttpServerResponse) => {
    const missing = Record.filter(defaults, (_, name) => !Headers.has(response.headers, name));
    return Effect.succeed(Record.isEmptyRecord(missing) ? response : HttpServerResponse.setHeaders(response, missing));
};
const headersMiddleware = (options: SecurityHeadersOptions = {}) => {
    const httpDefaults = buildSecurityHeaders(options, false);
    const httpsDefaults = buildSecurityHeaders(options, true);
    return HttpMiddleware.make((app) =>
        Effect.gen(function* () {
            const request = yield* HttpServerRequest.HttpServerRequest;
            const defaults = isHttpsRequest(request) ? httpsDefaults : httpDefaults;
            return yield* HttpEffect.withPreResponseHandler(app, setMissingHeaders(defaults));
        }),
    );
};
const canonicalOrigin = (value: string): string | undefined => {
    const parsed = URL.parse(value);
    return parsed === null || parsed.origin === 'null' ? undefined : parsed.origin;
};
const crossOriginProtection = (options: CrossOriginProtectionOptions = {}) => {
    const trusted = new Set(
        (options.trustedOrigins ?? []).flatMap((value) => {
            const origin = canonicalOrigin(value);
            return origin === undefined ? [] : [origin];
        }),
    );
    const allowSameSite = options.allowSameSite === true;
    return Effect.gen(function* () {
        const request = yield* HttpServerRequest.HttpServerRequest;
        if (SAFE_METHODS.has(request.method)) {
            return;
        }
        const { origin } = request.headers;
        const parsedOrigin = origin === undefined ? undefined : canonicalOrigin(origin);
        if (parsedOrigin !== undefined && trusted.has(parsedOrigin)) {
            return;
        }
        const site = request.headers['sec-fetch-site'];
        if (site !== undefined) {
            if (site === 'same-origin' || site === 'none' || (allowSameSite && site === 'same-site')) {
                return;
            }
            return yield* HttpApiError.Forbidden.make();
        }
        if (origin === undefined) {
            return;
        }
        const { host } = request.headers;
        const target = host === undefined ? undefined : canonicalOrigin(`${isHttpsRequest(request) ? 'https' : 'http'}://${host}`);
        if (parsedOrigin !== undefined && target !== undefined && parsedOrigin === target) {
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
    isHttpsRequest,
    headers: headersMiddleware,
    crossOriginProtection,
    noStore,
    clearSiteData,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Security };
