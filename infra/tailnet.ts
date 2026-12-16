import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, jsonStringify } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsers, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Cause, Effect, Record, Struct } from 'effect';
import type { Inventory } from '#/inventory';

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureTailnet = Effect.fnUntraced(function* ({ serverTags, tangPort, repository, webhookUrl }: Pick<Inventory, 'serverTags' | 'tangPort'> & Readonly<Record<'repository' | 'webhookUrl', string>>) {
    const reachers = ['autogroup:member', ...serverTags];
    const [{ devices = [] }, { users = [] }] = yield* Effect.all(
        [
            Effect.tryPromise({ try: () => getDevices(), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet devices are unreadable') }),
            Effect.tryPromise({ try: () => getUsers({ role: 'owner' }), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet owners are unreadable') }),
        ],
        { concurrency: 'unbounded' },
    );
    const logins = users.map(Struct.get('loginName'));
    const fleet = devices.filter(({ isExternal, user, tags = [] }) => !isExternal && (logins.includes(user) || tags.some((tag) => serverTags.includes(tag))));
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
                    nodeAttrs: [{ target: reachers, attr: ['funnel'] }],
                    tests: [
                        ...logins.map((src) => ({ src, accept: serverTags.flatMap((tag) => [`${tag}:22`, `${tag}:443`]) })),
                        ...serverTags.map((tag) => ({ src: tag, accept: [`${tag}:22`, `${tag}:443`, `${tag}:${tangPort}`, ...logins.map((login) => `${login}:22`)] })),
                    ],
                    // Retire both entries together once every server reports sshEnabled false.
                    ssh: [{ action: 'accept', src: reachers, dst: serverTags, users: ['autogroup:nonroot', 'root'] }],
                    sshTests: [...logins, ...serverTags].map((src) => ({ src, dst: serverTags, accept: ['root'] })),
                },
                undefined,
                '\t',
            )}\n`,
        }),
        settings: new TailnetSettings('tailnet', { devicesApprovalOn: false, devicesAutoUpdatesOn: true, httpsEnabled: true, usersApprovalOn: false, postureIdentityCollectionOn: false, aclsExternallyManagedOn: true, aclsExternalLink: `https://github.com/${repository}/blob/HEAD/${relative(workspaceRoot, import.meta.filename)}` }),
        dns: new DnsConfiguration('tailnet', { nameservers: [{ address: '1.1.1.1' }, { address: '2606:4700:4700::1111' }] }, { retainOnDelete: true, aliases: [{ type: 'tailscale:index/dnsPreferences:DnsPreferences' }] }),
        deviceKeys: fleet.map(({ name, nodeId }) => new DeviceKey(name, { deviceId: nodeId, keyExpiryDisabled: true })),
        webhook: new Webhook('tailnet', { endpointUrl: webhookUrl, subscriptions: ['categoryTailnetManagement', 'categoryDeviceMisconfigurations'] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureTailnet };
