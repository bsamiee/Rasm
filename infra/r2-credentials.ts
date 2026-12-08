import { hash } from 'node:crypto';
import { AccountToken, getAccountApiTokenPermissionGroupsListOutput, type R2Bucket } from '@pulumi/cloudflare';
import { all, jsonStringify, secret } from '@pulumi/pulumi';
import { Array, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const permissions = ['Workers R2 Storage Bucket Item Read', 'Workers R2 Storage Bucket Item Write'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const PermissionGroup = Schema.Struct({ id: Schema.NonEmptyString, name: Schema.Literals(permissions) });
const PermissionGroups = Schema.Array(PermissionGroup).check(Schema.isBetweenLength(permissions.length, permissions.length));

// --- [OPERATIONS] ----------------------------------------------------------------------

const r2Credentials = (bucket: R2Bucket, { name, title }: { readonly name: string; readonly title: string }) => {
    const token = new AccountToken(name, {
        accountId: bucket.accountId,
        name: title,
        policies: [
            {
                effect: 'allow',
                permissionGroups: getAccountApiTokenPermissionGroupsListOutput({ accountId: bucket.accountId, scope: 'com.cloudflare.edge.r2.bucket' }).results.apply((groups) =>
                    Schema.decodePromise(PermissionGroups)(Array.dedupeWith(groups.filter(Schema.is(PermissionGroup)), (left, right) => left.name === right.name)).then(Array.map(({ id }) => ({ id }))),
                ),
                resources: jsonStringify(all([bucket.accountId, bucket.name]).apply(([accountId, bucketName]) => ({ [`com.cloudflare.edge.r2.bucket.${accountId}_default_${bucketName}`]: '*' }))),
            },
        ],
    });
    return { accessKeyId: token.id, secretAccessKey: secret(token.value.apply((raw) => hash('sha256', raw))) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { r2Credentials };
