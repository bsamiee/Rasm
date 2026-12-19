import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, jsonStringify } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsers, Service, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Array, Cause, Config, Effect, Record, Struct } from 'effect';
import type { Inventory } from '#/inventory';

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureTailnet = Effect.fnUntraced(function* ({ serverTags, relayTags, exitTags, tailscaleServices, repository, webhookUrl }: Pick<Inventory, 'serverTags' | 'relayTags' | 'exitTags' | 'tailscaleServices'> & Readonly<Record<'repository' | 'webhookUrl', string>>) {
    const deferEndpoint = yield* Config.Boolean('DEFER_WEBHOOK_ENDPOINT').pipe(Config.withDefault(false));
    const reachers = ['autogroup:member', ...serverTags];
    const [{ devices = [] }, { users = [] }] = yield* Effect.all(
        [Effect.tryPromise({ try: () => getDevices(), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet devices are unreadable') }), Effect.tryPromise({ try: () => getUsers({ role: 'owner' }), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet owners are unreadable') })],
        { concurrency: 'unbounded' },
    );
    const logins = new Set(users.map(Struct.get('loginName')));
    const services = Record.mapEntries(tailscaleServices, ({ ports }, name) => [`svc:${name}`, new Service(name, { name: `svc:${name}`, ports: [...ports] })]);
    const fleet = devices.filter(({ isExternal, user, tags }) => !isExternal && tags.length === 0 && logins.has(user));
    const advertisers = Record.mapEntries(tailscaleServices, ({ hosts }, name) => [`svc:${name}`, Array.dedupe(Record.values(hosts).flatMap(Struct.get('tags')))]);
    const owners = Array.dedupe([...serverTags, ...relayTags, ...exitTags, ...Record.values(advertisers).flat()]);
    return {
        services,
        policy: new Acl(
            'tailnet',
            {
                overwriteExistingContent: true,
                acl: interpolate`${jsonStringify(
                    {
                        tagOwners: Record.fromIterableWith(owners, (tag) => [tag, []]),
                        autoApprovers: { ...(exitTags.length > 0 && { exitNode: exitTags }), services: advertisers },
                        grants: [{ src: reachers, dst: ['*'], ip: ['*'] }, ...(relayTags.length > 0 ? [{ src: reachers, dst: relayTags, app: { 'tailscale.com/cap/relay': [] } }] : [])],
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
        deviceKeys: fleet.map(({ name, nodeId }) => new DeviceKey(nodeId, { deviceId: nodeId, keyExpiryDisabled: true }, { aliases: [{ name }] })),
        webhook: new Webhook('tailnet', { endpointUrl: webhookUrl, subscriptions: ['categoryTailnetManagement', 'categoryDeviceMisconfigurations'] }, { ignoreChanges: deferEndpoint ? ['endpointUrl'] : [] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureTailnet };
