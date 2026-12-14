import { type R2Bucket, R2BucketCors, R2BucketLifecycle } from '@pulumi/cloudflare';
import type { CustomResourceOptions } from '@pulumi/pulumi';
import { Duration, Record } from 'effect';
import type { App } from '#/app';

// --- [OPERATIONS] ----------------------------------------------------------------------

const afterAge = (age: Duration.Duration) => ({ condition: { type: 'Age', maxAge: Math.ceil(Duration.toSeconds(age)) } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const createR2BucketRules = (
    name: string,
    { accountId, name: bucketName, jurisdiction }: R2Bucket,
    { abortMultipartUpload, expire = {}, infrequentAccess = {}, cors = [] }: Omit<(typeof App.Bucket)['Type'], 'expire'> & { readonly expire?: Record.ReadonlyRecord<string, Duration.Duration> | undefined },
    options: CustomResourceOptions = {},
) => [
    new R2BucketLifecycle(
        name,
        {
            accountId,
            bucketName,
            jurisdiction,
            rules: [
                { id: 'abort', enabled: true, conditions: { prefix: '' }, abortMultipartUploadsTransition: afterAge(abortMultipartUpload) },
                ...Record.collect(expire, (prefix, age) => ({ id: `expire ${prefix}*`, enabled: true, conditions: { prefix }, deleteObjectsTransition: afterAge(age) })),
                ...Record.collect(infrequentAccess, (prefix, age) => ({ id: `infrequent access ${prefix}*`, enabled: true, conditions: { prefix }, storageClassTransitions: [{ storageClass: 'InfrequentAccess', ...afterAge(age) }] })),
            ],
        },
        options,
    ),
    ...(cors.length === 0
        ? []
        : [
              new R2BucketCors(
                  name,
                  {
                      accountId,
                      bucketName,
                      jurisdiction,
                      rules: cors.map(({ origins, methods, headers, exposeHeaders, maxAge }) => ({
                          allowed: { origins: [...origins], methods: [...methods], headers: [...headers] },
                          exposeHeaders: [...exposeHeaders],
                          maxAgeSeconds: Math.ceil(Duration.toSeconds(maxAge)),
                      })),
                  },
                  options,
              ),
          ]),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createR2BucketRules };
