import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, jsonStringify } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsersOutput, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Array, Cause, Effect, Order, Record, Struct } from 'effect';
import type { Fleet } from '#/fleet';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tailnet = Effect.fnUntraced(function* ({ serverTags, repository, receiver }: Pick<Fleet, 'serverTags'> & Readonly<Record<'repository' | 'receiver', string>>) {
    const allowedTags = new Set(serverTags);
    const { devices = [] } = yield* Effect.tryPromise({
        try: () => getDevices({ filters: [{ name: 'tags', values: [...serverTags] }] }),
        catch: (cause) => new Cause.UnknownError(cause, 'Tailnet devices are unreadable'),
    });
    const owners = getUsersOutput({ role: 'owner' }).apply(({ users = [] }) => users.map(Struct.get('loginName')));
    return {
        policy: new Acl('tailnet', {
            overwriteExistingContent: true,
            acl: interpolate`${jsonStringify(
                {
                    tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, []]),
                    autoApprovers: { exitNode: serverTags },
                    grants: [
                        { src: ['autogroup:member'], dst: ['*'], ip: ['*'] },
                        { src: serverTags, dst: serverTags, ip: ['tcp:443', 'udp:443'] },
                        { src: serverTags, dst: serverTags, app: { 'tailscale.com/cap/relay': [] } },
                    ],
                    ssh: [{ action: 'accept', src: ['autogroup:member'], dst: serverTags, users: ['autogroup:nonroot', 'root'] }],
                    nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
                    tests: owners.apply((logins) => [...logins.map((src) => ({ src, accept: serverTags.flatMap((tag) => [`${tag}:22`, `${tag}:443`]) })), ...serverTags.map((tag) => ({ src: tag, accept: [`${tag}:443`], deny: [`${tag}:22`] }))]),
                    sshTests: owners.apply((logins) => logins.map((src) => ({ src, dst: serverTags, accept: ['root'] }))),
                },
                undefined,
                '\t',
            )}\n`,
        }),
        settings: new TailnetSettings('tailnet', { devicesApprovalOn: false, devicesAutoUpdatesOn: true, httpsEnabled: true, usersApprovalOn: false, aclsExternallyManagedOn: true, aclsExternalLink: `https://github.com/${repository}/blob/HEAD/${relative(workspaceRoot, import.meta.filename)}` }),
        dns: new DnsConfiguration('tailnet', {}, { retainOnDelete: true, aliases: [{ type: 'tailscale:index/dnsPreferences:DnsPreferences' }] }),
        servers: Array.sortWith(
            devices.filter(({ tags, isExternal }) => !isExternal && tags.some((tag) => allowedTags.has(tag))),
            Struct.get('name'),
            Order.String,
        ).map(({ name, nodeId }) => new DeviceKey(name, { deviceId: nodeId, keyExpiryDisabled: true })),
        events: new Webhook('tailnet', { endpointUrl: receiver, subscriptions: ['categoryTailnetManagement', 'categoryDeviceMisconfigurations'] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tailnet };
