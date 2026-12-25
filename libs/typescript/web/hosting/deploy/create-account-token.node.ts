import { AccountToken, getAccountApiTokenPermissionGroupsListOutput } from '@pulumi/cloudflare';
import { type CustomResourceOptions, type Input, invokeOutputOptionsFromResourceOptions, jsonStringify, output } from '@pulumi/pulumi';
import { Array, Option, Record } from 'effect';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const createAccountToken = (
    name: string,
    { accountId, scope, permissions, resources, title = name }: { readonly accountId: Input<string>; readonly scope: `com.cloudflare.${string}`; readonly permissions: Array.NonEmptyReadonlyArray<string>; readonly resources: Input<readonly Input<string>[]>; readonly title?: string },
    options: CustomResourceOptions = {},
) =>
    new AccountToken(
        name,
        {
            accountId,
            name: title,
            policies: [
                {
                    effect: 'allow',
                    permissionGroups: getAccountApiTokenPermissionGroupsListOutput({ accountId, scope }, invokeOutputOptionsFromResourceOptions(options)).results.apply((groups) =>
                        permissions.map((permission) =>
                            Array.findFirst(groups, (group) => group.name === permission).pipe(
                                Option.map(({ id }) => ({ id })),
                                Option.getOrThrowWith(() => HostingError.of({ _tag: 'Missing' }, permission)),
                            ),
                        ),
                    ),
                    resources: jsonStringify(output(resources).apply((identifiers) => Record.fromIterableWith(identifiers, (identifier) => [`${scope}.${identifier}`, '*']))),
                },
            ],
        },
        options,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { createAccountToken };
