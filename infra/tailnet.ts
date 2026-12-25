import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, jsonStringify } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsers, Service, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Cause, Effect, Record, Struct } from 'effect';
import type { Inventory } from '#/inventory';

// --- [VALUES] --------------------------------------------------------------------------

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureTailnet = Effect.fnUntraced(function* ({ serverTags, tailscaleServices, repository, webhooks }: Pick<Inventory, 'serverTags' | 'tailscaleServices'> & { readonly repository: string; readonly webhooks: Record.ReadonlyRecord<string, URL> }) {
    const sources = ['autogroup:member', ...serverTags];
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
                            { src: sources, dst: ['*'], ip: ['*'] },
                            { src: sources, dst: serverTags, app: { 'tailscale.com/cap/relay': [] } },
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
        dns: new DnsConfiguration('tailnet', {}, { retainOnDelete: true }),
        deviceKeys: devices.filter(({ isExternal, user, tags }) => !isExternal && (tags.length > 0 || logins.has(user))).map(({ nodeId }) => new DeviceKey(nodeId, { deviceId: nodeId, keyExpiryDisabled: true })),
        webhookSecrets: Record.map(
            Record.filter(webhooks, (_, variable) => variable === 'TAILSCALE_WEBHOOK_SECRET'),
            ({ href }) => new Webhook('tailnet', { endpointUrl: href, subscriptions: ['categoryTailnetManagement', 'categoryDeviceMisconfigurations'] }).secret,
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureTailnet };
