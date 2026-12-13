import { R2Bucket, R2BucketCors, R2BucketLifecycle } from '@pulumi/cloudflare';
import type { CustomResourceOptions } from '@pulumi/pulumi';
import type { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { R2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Array, Duration, type Effect, Record, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Plan = Effect.Success<ReturnType<typeof planContainer>>['buckets'][string];

// --- [OPERATIONS] ----------------------------------------------------------------------

const aged = (age: Duration.Duration) => ({ condition: { type: 'Age', maxAge: Math.ceil(Duration.toSeconds(age)) } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Store = (name: string, { accountId, buckets, ...grant }: { readonly accountId: string; readonly buckets: Array.NonEmptyReadonlyArray<readonly [bucket: string, plan: Plan]> } & Omit<Parameters<typeof R2Credentials>[1], 'buckets'>, options: CustomResourceOptions = {}) => {
    const stores = Array.map(buckets, ([bucket, { protect, abortMultipartUpload, expire, cors }]) => {
        const store = new R2Bucket(bucket, { accountId, name: bucket, forceDestroy: !protect }, { ...options, protect });
        const rules = [{ id: 'abort', enabled: true, conditions: { prefix: '' }, abortMultipartUploadsTransition: aged(abortMultipartUpload) }, ...Record.collect(expire, (prefix, age) => ({ id: `expire ${prefix}*`, enabled: true, conditions: { prefix }, deleteObjectsTransition: aged(age) }))];
        return {
            store,
            configured: [
                new R2BucketLifecycle(`${bucket}-lifecycle`, { accountId, bucketName: store.name, rules }, options),
                ...Array.match(cors, {
                    onEmpty: () => [],
                    onNonEmpty: (allowed) => [
                        new R2BucketCors(
                            `${bucket}-cors`,
                            {
                                accountId,
                                bucketName: store.name,
                                rules: allowed.map(({ origins, methods, headers, exposeHeaders, maxAge }) => ({ allowed: { origins: [...origins], methods: [...methods], headers: [...headers] }, exposeHeaders: [...exposeHeaders], maxAgeSeconds: Math.ceil(Duration.toSeconds(maxAge)) })),
                            },
                            options,
                        ),
                    ],
                }),
            ],
        };
    });
    return { ...R2Credentials(name, { ...grant, buckets: Array.map(stores, Struct.get('store')) }, options), configured: stores.flatMap(Struct.get('configured')) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Store };
