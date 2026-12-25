import { hash } from 'node:crypto';
import type { R2Bucket } from '@pulumi/cloudflare';
import { all, type CustomResourceOptions, secret } from '@pulumi/pulumi';
import { Array, Predicate, Result } from 'effect';
import { createAccountToken } from '#/deploy/create-account-token.node';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const createR2Credentials = (name: string, { buckets, access, title }: { readonly buckets: Array.NonEmptyReadonlyArray<R2Bucket>; readonly access: Array.NonEmptyReadonlyArray<'Read' | 'Write'>; readonly title?: string }, options?: CustomResourceOptions) => {
    const locations = all(buckets.map((bucket) => all([bucket.accountId, bucket.jurisdiction, bucket.name])));
    const token = createAccountToken(
        name,
        {
            accountId: Array.headNonEmpty(buckets).accountId,
            scope: 'com.cloudflare.edge.r2.bucket',
            permissions: Array.map(access, (operation) => `Workers R2 Storage Bucket Item ${operation}`),
            resources: locations.apply((bucketLocations) => bucketLocations.map((location) => location.join('_'))),
            ...(title !== undefined && { title }),
        },
        options,
    );
    const endpoint = locations.apply((bucketLocations) =>
        Result.liftPredicate(
            Array.dedupe(bucketLocations.map(([account, jurisdiction]) => (jurisdiction === 'default' ? account : `${account}.${jurisdiction}`))),
            (hosts) => Predicate.isTupleOf(hosts, 1),
            () => HostingError.of({ _tag: 'Invalid' }, `${name}.jurisdiction`),
        ).pipe(
            Result.map(([host]) => new URL(`https://${host}.r2.cloudflarestorage.com`)),
            Result.getOrThrow,
        ),
    );
    const accessKeyId = token.id;
    const secretAccessKey = secret(token.value.apply((value) => hash('sha256', value)));
    return { endpoint, accessKeyId, secretAccessKey, variables: { AWS_ENDPOINT_URL_S3: endpoint.origin, AWS_REGION: 'auto' }, secrets: { AWS_ACCESS_KEY_ID: secret(accessKeyId), AWS_SECRET_ACCESS_KEY: secretAccessKey } };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { createR2Credentials };
