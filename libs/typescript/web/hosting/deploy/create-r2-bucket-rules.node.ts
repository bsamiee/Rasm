import { type R2Bucket, R2BucketCors, R2BucketEventNotification, R2BucketLifecycle, R2BucketLock } from '@pulumi/cloudflare';
import type { CustomResourceOptions, Input } from '@pulumi/pulumi';
import { Duration, Record } from 'effect';
import type { App } from '#/app';

// --- [TYPES] ---------------------------------------------------------------------------

type Rules = (typeof App.Bucket)['Type'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const ageTransition = (age: Duration.Duration) => ({ condition: { type: 'Age', maxAge: Math.ceil(Duration.toSeconds(age)) } });

const createR2BucketRules = (
    name: string,
    { accountId, name: bucketName, jurisdiction }: R2Bucket,
    {
        abortMultipartUpload,
        expire = {},
        infrequentAccess = {},
        lock = {},
        cors = [],
        notify = [],
    }: Pick<Rules, 'abortMultipartUpload' | 'infrequentAccess' | 'lock' | 'cors'> & { readonly expire?: Record.ReadonlyRecord<string, Duration.Duration> | undefined; readonly notify?: readonly { readonly queue: string; readonly queueId: Input<string>; readonly events: NonNullable<Rules['notify']>[string] }[] },
    options: CustomResourceOptions = {},
) => {
    const bucket = { accountId, bucketName, jurisdiction };
    return [
        new R2BucketLifecycle(
            name,
            {
                ...bucket,
                rules: [
                    { id: 'abort', enabled: true, conditions: { prefix: '' }, abortMultipartUploadsTransition: ageTransition(abortMultipartUpload) },
                    ...Record.collect(expire, (prefix, age) => ({ id: `expire ${prefix}*`, enabled: true, conditions: { prefix }, deleteObjectsTransition: ageTransition(age) })),
                    ...Record.collect(infrequentAccess, (prefix, age) => ({ id: `infrequent access ${prefix}*`, enabled: true, conditions: { prefix }, storageClassTransitions: [{ storageClass: 'InfrequentAccess', ...ageTransition(age) }] })),
                ],
            },
            options,
        ),
        ...(Record.isEmptyRecord(lock)
            ? []
            : [new R2BucketLock(name, { ...bucket, rules: Record.collect(lock, (prefix, age) => ({ id: `lock ${prefix}*`, enabled: true, prefix, condition: Duration.isFinite(age) ? { type: 'Age', maxAgeSeconds: Math.ceil(Duration.toSeconds(age)) } : { type: 'Indefinite' } })) }, options)]),
        ...(cors.length === 0
            ? []
            : [new R2BucketCors(name, { ...bucket, rules: cors.map(({ origins, methods, headers, exposeHeaders, maxAge }) => ({ allowed: { origins: [...origins], methods: [...methods], headers: [...headers] }, exposeHeaders: [...exposeHeaders], maxAgeSeconds: Math.ceil(Duration.toSeconds(maxAge)) })) }, options)]),
        ...notify.map(({ queue, queueId, events }) => new R2BucketEventNotification(`${name}-${queue}`, { ...bucket, queueId, rules: events.map(({ actions, ...filter }) => ({ actions: [...actions], ...filter })) }, options)),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { createR2BucketRules };
