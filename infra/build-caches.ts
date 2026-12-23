import { R2Bucket, R2CustomDomain, Ruleset } from '@pulumi/cloudflare';
import type { Input } from '@pulumi/pulumi';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Duration, Record } from 'effect';
import type { Inventory } from '#/inventory';

// --- [VALUES] --------------------------------------------------------------------------

const caches = { nixCache: { abortMultipartUpload: Duration.days(2) }, nxCache: { abortMultipartUpload: Duration.days(1), expire: { '': Duration.days(30) } } };

// --- [COMPOSITION] ---------------------------------------------------------------------

const createBuildCaches = ({ nixCacheUrl: { hostname }, cloudflare: { accountId, buckets }, zoneId }: Pick<Inventory, 'nixCacheUrl' | 'cloudflare'> & { readonly zoneId: Input<string> }) => {
    const stores = Record.map(caches, (rules, cache) => {
        const name = buckets[cache];
        const bucket = new R2Bucket(name, { accountId, name }, { protect: true });
        createR2BucketRules(`${name}-lifecycle`, bucket, rules);
        return { bucket, ...createR2Credentials(`${name}-r2`, { buckets: [bucket], access: ['Read', 'Write'], title: `${name} R2` }) };
    });
    const nixCacheDomain = new R2CustomDomain(hostname, { accountId, bucketName: stores.nixCache.bucket.name, domain: hostname, enabled: true, minTls: '1.2', zoneId });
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
                expression: `(http.host eq "${hostname}" and starts_with(http.request.uri.path, "/nar/"))`,
                action: 'set_cache_settings',
                actionParameters: { cache: true, edgeTtl: { mode: 'override_origin', default: Duration.toSeconds(Duration.days(30)), statusCodeTtls: [{ statusCode: 404, value: -1 }] } },
            },
            {
                ref: 'nix_cache_metadata',
                description: 'Cache 200 Nix narinfo and cache info for 300s without caching 404 responses',
                enabled: true,
                expression: `(http.host eq "${hostname}" and (ends_with(http.request.uri.path, ".narinfo") or http.request.uri.path eq "/nix-cache-info"))`,
                action: 'set_cache_settings',
                actionParameters: { cache: true, edgeTtl: { mode: 'bypass_by_default', statusCodeTtls: [{ statusCode: 200, value: Duration.toSeconds(Duration.minutes(5)) }] } },
            },
        ],
    });
    return { ...stores, nixCacheDomain, nixCacheRules };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { createBuildCaches };
