import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, jsonStringify } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsersOutput, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Cause, Effect, Record, Struct } from 'effect';
import type { Inventory } from '#/inventory';

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureTailnet = Effect.fnUntraced(function* ({ serverTags, tangPort, repository, webhookUrl }: Pick<Inventory, 'serverTags' | 'tangPort'> & Readonly<Record<'repository' | 'webhookUrl', string>>) {
    const reachers = ['autogroup:member', ...serverTags];
    const { devices = [] } = yield* Effect.tryPromise({ try: () => getDevices({ filters: [{ name: 'tags', values: [...serverTags] }] }), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet devices are unreadable') });
    const ownerLogins = getUsersOutput({ role: 'owner' }).apply(({ users = [] }) => users.map(Struct.get('loginName')));
    return {
        policy: new Acl('tailnet', {
            overwriteExistingContent: true,
            acl: interpolate`${jsonStringify(
                {
                    tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, []]),
                    autoApprovers: { exitNode: serverTags },
                    grants: [
                        { src: reachers, dst: ['*'], ip: ['*'] },
                        { src: reachers, dst: serverTags, app: { 'tailscale.com/cap/relay': [] } },
                    ],
                    ssh: [{ action: 'accept', src: reachers, dst: serverTags, users: ['autogroup:nonroot', 'root'] }],
                    nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
                    tests: ownerLogins.apply((logins) => [...logins.map((src) => ({ src, accept: serverTags.flatMap((tag) => [`${tag}:22`, `${tag}:443`]) })), ...serverTags.map((tag) => ({ src: tag, accept: [`${tag}:22`, `${tag}:443`, `${tag}:${tangPort}`, ...logins.map((login) => `${login}:22`)] }))]),
                    sshTests: ownerLogins.apply((logins) => [...logins, ...serverTags].map((src) => ({ src, dst: serverTags, accept: ['root'] }))),
                },
                undefined,
                '\t',
            )}\n`,
        }),
        settings: new TailnetSettings('tailnet', { devicesApprovalOn: false, devicesAutoUpdatesOn: true, httpsEnabled: true, usersApprovalOn: false, aclsExternallyManagedOn: true, aclsExternalLink: `https://github.com/${repository}/blob/HEAD/${relative(workspaceRoot, import.meta.filename)}` }),
        dns: new DnsConfiguration('tailnet', { nameservers: [{ address: '1.1.1.1' }, { address: '2606:4700:4700::1111' }] }, { retainOnDelete: true, aliases: [{ type: 'tailscale:index/dnsPreferences:DnsPreferences' }] }),
        deviceKeys: devices.filter(({ isExternal }) => !isExternal).map(({ name, nodeId }) => new DeviceKey(name, { deviceId: nodeId, keyExpiryDisabled: true })),
        webhook: new Webhook('tailnet', { endpointUrl: webhookUrl, subscriptions: ['categoryTailnetManagement', 'categoryDeviceMisconfigurations'] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureTailnet };
