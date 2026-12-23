import { hash } from 'node:crypto';
import { AccountToken, getAccountApiTokenPermissionGroupsListOutput, type R2Bucket } from '@pulumi/cloudflare';
import { all, type CustomResourceOptions, invokeOutputOptionsFromResourceOptions, jsonStringify, secret } from '@pulumi/pulumi';
import { Array, Predicate, Record, Result } from 'effect';
import { HostingError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const BUCKET_SCOPE = 'com.cloudflare.edge.r2.bucket';
const PERMISSION_GROUPS = { Read: 'Workers R2 Storage Bucket Item Read', Write: 'Workers R2 Storage Bucket Item Write' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const createR2Credentials = (name: string, { buckets, access, title = name }: { readonly buckets: Array.NonEmptyReadonlyArray<R2Bucket>; readonly access: Array.NonEmptyReadonlyArray<keyof typeof PERMISSION_GROUPS>; readonly title?: string }, options: CustomResourceOptions = {}) => {
    const { accountId } = Array.headNonEmpty(buckets);
    const located = all(buckets.map((bucket) => all([bucket.accountId, bucket.jurisdiction, bucket.name])));
    const wanted: ReadonlySet<string> = new Set(access.map((operation) => PERMISSION_GROUPS[operation]));
    const token = new AccountToken(
        name,
        {
            accountId,
            name: title,
            policies: [
                {
                    effect: 'allow',
                    permissionGroups: getAccountApiTokenPermissionGroupsListOutput({ accountId, scope: BUCKET_SCOPE }, invokeOutputOptionsFromResourceOptions(options)).results.apply((groups) =>
                        Result.getOrThrow(
                            Result.liftPredicate(
                                groups.filter((group) => wanted.has(group.name)).map(({ id }) => ({ id })),
                                (found) => found.length === wanted.size,
                                () => HostingError.of({ _tag: 'Invalid' }, [...wanted].join(', ')),
                            ),
                        ),
                    ),
                    resources: jsonStringify(located.apply((held) => Record.fromIterableWith(held, ([account, jurisdiction, bucket]) => [`${BUCKET_SCOPE}.${account}_${jurisdiction}_${bucket}`, '*']))),
                },
            ],
        },
        options,
    );
    const endpoint = located.apply((held) =>
        Result.getOrThrow(
            Result.liftPredicate(
                Array.dedupe(held.map(([account, jurisdiction]) => (jurisdiction === 'default' ? account : `${account}.${jurisdiction}`))),
                (hosts) => Predicate.isTupleOf(hosts, 1),
                () => HostingError.of({ _tag: 'Invalid' }, `${name}.jurisdiction`),
            ).pipe(Result.map(([host]) => new URL(`https://${host}.r2.cloudflarestorage.com`))),
        ),
    );
    const accessKeyId = token.id;
    const secretAccessKey = secret(token.value.apply((value) => hash('sha256', value)));
    return { endpoint, accessKeyId, secretAccessKey, variables: { AWS_ENDPOINT_URL_S3: endpoint.origin, AWS_REGION: 'auto' }, secrets: { AWS_ACCESS_KEY_ID: secret(accessKeyId), AWS_SECRET_ACCESS_KEY: secretAccessKey } };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { createR2Credentials };
