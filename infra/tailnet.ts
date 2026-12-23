import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, jsonStringify } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsers, Service, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Cause, Config, Effect, Record, Struct } from 'effect';
import type { Inventory } from '#/inventory';

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureTailnet = Effect.fnUntraced(function* ({ serverTags, tailscaleServices, repository, webhookUrl }: Pick<Inventory, 'serverTags' | 'tailscaleServices'> & Readonly<Record<'repository' | 'webhookUrl', string>>) {
    const deferEndpoint = yield* Config.Boolean('DEFER_WEBHOOK_ENDPOINT').pipe(Config.withDefault(false));
    const reachers = ['autogroup:member', ...serverTags];
    const [{ devices = [] }, { users = [] }] = yield* Effect.all(
        [Effect.tryPromise({ try: () => getDevices(), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet devices are unreadable') }), Effect.tryPromise({ try: () => getUsers({ role: 'owner' }), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet owners are unreadable') })],
        { concurrency: 'unbounded' },
    );
    const logins = new Set(users.map(Struct.get('loginName')));
    const services = Record.mapEntries(tailscaleServices, (ports, name) => [`svc:${name}`, new Service(name, { name: `svc:${name}`, ports: [...ports] })]);
    return {
        services,
        policy: new Acl(
            'tailnet',
            {
                overwriteExistingContent: true,
                acl: interpolate`${jsonStringify(
                    {
                        tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, []]),
                        autoApprovers: { exitNode: serverTags, services: Record.map(services, () => serverTags) },
                        grants: [
                            { src: reachers, dst: ['*'], ip: ['*'] },
                            { src: reachers, dst: serverTags, app: { 'tailscale.com/cap/relay': [] } },
                        ],
                    },
                    undefined,
                    '\t',
                )}\n`,
            },
            { dependsOn: Record.values(services) },
        ),
        settings: new TailnetSettings('tailnet', {
            devicesApprovalOn: false,
            devicesAutoUpdatesOn: true,
            httpsEnabled: true,
            usersApprovalOn: false,
            postureIdentityCollectionOn: false,
            aclsExternallyManagedOn: true,
            aclsExternalLink: `https://github.com/${repository}/blob/HEAD/${relative(workspaceRoot, import.meta.filename)}`,
        }),
        dns: new DnsConfiguration('tailnet', {}, { retainOnDelete: true, aliases: [{ type: 'tailscale:index/dnsPreferences:DnsPreferences' }] }),
        deviceKeys: devices.filter(({ isExternal, user, tags }) => !isExternal && (tags.length > 0 || logins.has(user))).map(({ name, nodeId }) => new DeviceKey(nodeId, { deviceId: nodeId, keyExpiryDisabled: true }, { aliases: [{ name }] })),
        webhook: new Webhook('tailnet', { endpointUrl: webhookUrl, subscriptions: ['categoryTailnetManagement', 'categoryDeviceMisconfigurations'] }, { ignoreChanges: deferEndpoint ? ['endpointUrl'] : [] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureTailnet };
