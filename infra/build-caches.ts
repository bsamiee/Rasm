import { R2Bucket, R2CustomDomain, Ruleset } from '@pulumi/cloudflare';
import type { Input } from '@pulumi/pulumi';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Duration, Record } from 'effect';
import type { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

const caches = {
    nixCache: { protect: true, abortMultipartUpload: Duration.days(2) },
    nxCache: { protect: true, abortMultipartUpload: Duration.days(1), expire: { '': Duration.days(30) } },
    ciCache: { protect: false, abortMultipartUpload: Duration.days(1), expire: { '': Duration.days(14) } },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const createBuildCaches = ({ domain, cloudflare: { accountId, buckets: bucketNames }, zoneId }: Pick<Inventory, 'domain' | 'cloudflare'> & { readonly zoneId: Input<string> }) => {
    const buckets = Record.map(caches, ({ protect, ...rules }, cache) => {
        const name = bucketNames[cache];
        const bucket = new R2Bucket(name, { accountId, name, forceDestroy: !protect }, { protect });
        createR2BucketRules(`${name}-lifecycle`, bucket, rules);
        return { bucket, ...createR2Credentials(`${name}-r2`, { buckets: [bucket], access: ['Read', 'Write'], title: `${name} R2` }) };
    });
    const nixCacheHost = `nix-cache.${domain}`;
    const nixCacheDomain = new R2CustomDomain(nixCacheHost, { accountId, bucketName: buckets.nixCache.bucket.name, domain: nixCacheHost, enabled: true, minTls: '1.2', zoneId });
    const nixCacheRules = new Ruleset('nix-cache-rules', {
        zoneId,
        name: 'Nix cache edge rules',
        kind: 'zone',
        phase: 'http_request_cache_settings',
        rules: [
            {
                ref: 'nix_cache_nar',
                description: 'Cache immutable Nix NAR archives for 30 days without caching 404 responses',
                enabled: true,
                expression: `(http.host eq "${nixCacheHost}" and starts_with(http.request.uri.path, "/nar/"))`,
                action: 'set_cache_settings',
                actionParameters: {
                    cache: true,
                    edgeTtl: {
                        mode: 'override_origin',
                        default: Duration.toSeconds(Duration.days(30)),
                        statusCodeTtls: [{ statusCode: 404, value: -1 }],
                    },
                },
            },
            {
                ref: 'nix_cache_metadata',
                description: 'Cache 200 Nix narinfo and cache info for 300s without caching 404 responses',
                enabled: true,
                expression: `(http.host eq "${nixCacheHost}" and (ends_with(http.request.uri.path, ".narinfo") or http.request.uri.path eq "/nix-cache-info"))`,
                action: 'set_cache_settings',
                actionParameters: {
                    cache: true,
                    edgeTtl: {
                        mode: 'bypass_by_default',
                        statusCodeTtls: [{ statusCode: 200, value: Duration.toSeconds(Duration.minutes(5)) }],
                    },
                },
            },
        ],
    });
    return {
        ...buckets,
        ciCacheReadCredentials: createR2Credentials(`${bucketNames.ciCache}-read-r2`, { buckets: [buckets.ciCache.bucket], access: ['Read'], title: `${bucketNames.ciCache} Read R2` }),
        nixCacheDomain,
        nixCacheRules,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { createBuildCaches };
