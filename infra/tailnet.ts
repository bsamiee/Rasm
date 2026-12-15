import { relative } from 'node:path';
import process from 'node:process';
import { workspaceRoot } from '@nx/devkit';
import { dynamic, interpolate, jsonStringify } from '@pulumi/pulumi';
import type { Input } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsersOutput, Service, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Array, Cause, Effect, Order, pipe, Record, Struct } from 'effect';
import type { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

// Sets a device's approval for a Service through the provider's OAuth client, where accepted names the statuses past 2xx that already leave that state
const setServiceApproval = ({ service, deviceId }: Readonly<Record<'service' | 'deviceId', string>>, approved: boolean, accepted: ReadonlyArray<number>) =>
    fetch('https://api.tailscale.com/api/v2/oauth/token', { method: 'POST', body: new URLSearchParams({ grant_type: 'client_credentials', client_id: process.env['TAILSCALE_OAUTH_CLIENT_ID'] ?? '', client_secret: process.env['TAILSCALE_OAUTH_CLIENT_SECRET'] ?? '' }) })
        .then((token) => (token.ok ? token.json() : Promise.reject(new Error(`Tailscale OAuth token request answered ${token.status}`))))
        .then(({ access_token }: { readonly access_token: string }) => fetch(`https://api.tailscale.com/api/v2/tailnet/-/services/${service}/device/${deviceId}/approved`, { method: 'POST', headers: { authorization: `Bearer ${access_token}`, 'content-type': 'application/json' }, body: JSON.stringify({ approved }) }))
        .then((response) => (response.ok || accepted.includes(response.status) ? undefined : Promise.reject(new Error(`${service} approval on ${deviceId} answered ${response.status}`))));
const serviceApprovals: dynamic.ResourceProvider<Readonly<Record<'service' | 'deviceId', string>>, Readonly<Record<'service' | 'deviceId', string>>> = {
    create: (inputs) => setServiceApproval(inputs, true, []).then(() => ({ id: `${inputs.service}/${inputs.deviceId}`, outs: inputs })),
    // A device deleted with its host answers 404 and holds no approval
    delete: (_, outputs) => setServiceApproval(outputs, false, [404]),
};

// --- [MODELS] --------------------------------------------------------------------------

// Tailscale applies autoApprovers only to advertisements it receives after the Service exists, and a host advertises the Services its roles declare before Pulumi creates them
class ServiceApproval extends dynamic.Resource {
    constructor(name: string, props: Readonly<Record<'service' | 'deviceId', Input<string>>>) {
        super(serviceApprovals, name, props, {}, 'tailscale', 'ServiceApproval');
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureTailnet = Effect.fnUntraced(function* ({ serverTags, tangPort, tailnetServices, repository, webhookUrl }: Pick<Inventory, 'serverTags' | 'tangPort' | 'tailnetServices'> & Readonly<Record<'repository' | 'webhookUrl', string>>) {
    const serverTagSet = new Set(serverTags);
    const reachers = ['autogroup:member', ...serverTags];
    const { devices = [] } = yield* Effect.tryPromise({ try: () => getDevices({ filters: [{ name: 'tags', values: [...serverTags] }] }), catch: (cause) => new Cause.UnknownError(cause, 'Tailnet devices are unreadable') });
    const nodeIds = Record.fromIterableWith(devices, ({ name, nodeId }) => [name, nodeId]);
    // Hosts not yet on the tailnet advertise after their Service exists, which autoApprovers admit
    const services = Record.collect(tailnetServices, (name, { ports, hosts }) => ({ name, svc: `svc:${name}`, ports, deviceIds: Array.getSomes(hosts.map((host) => Record.get(nodeIds, host))) }));
    const ownerLogins = getUsersOutput({ role: 'owner' }).apply(({ users = [] }) => users.map(Struct.get('loginName')));
    return {
        policy: new Acl('tailnet', {
            overwriteExistingContent: true,
            acl: interpolate`${jsonStringify(
                {
                    tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, []]),
                    // Server-tagged hosts serve the Services Forge declares without a review
                    autoApprovers: { exitNode: serverTags, services: Record.fromIterableWith(services, ({ svc }) => [svc, serverTags]) },
                    grants: [
                        { src: ['autogroup:member'], dst: ['*'], ip: ['*'] },
                        { src: serverTags, dst: ['*'], ip: ['*'] },
                        ...Array.match(services, { onEmpty: () => [], onNonEmpty: (declared) => [{ src: reachers, dst: declared.map(Struct.get('svc')), ip: ['*'] }] }),
                        // Devices behind NAT reach each other through the servers' peer relays
                        { src: reachers, dst: serverTags, app: { 'tailscale.com/cap/relay': [] } },
                    ],
                    ssh: [{ action: 'accept', src: reachers, dst: serverTags, users: ['autogroup:nonroot', 'root'] }],
                    nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
                    tests: ownerLogins.apply((logins) => [...logins.map((src) => ({ src, accept: [...serverTags.flatMap((tag) => [`${tag}:22`, `${tag}:443`]), ...services.flatMap(({ svc, ports }) => ports.map(([, port]) => `${svc}:${port}`))] })), ...serverTags.map((tag) => ({ src: tag, accept: [`${tag}:22`, `${tag}:443`, `${tag}:${tangPort}`, ...logins.map((login) => `${login}:22`)] }))]),
                    sshTests: ownerLogins.apply((logins) => [...logins, ...serverTags].map((src) => ({ src, dst: serverTags, accept: ['root'] }))),
                },
                undefined,
                '\t',
            )}\n`,
        }),
        settings: new TailnetSettings('tailnet', { devicesApprovalOn: false, devicesAutoUpdatesOn: true, httpsEnabled: true, usersApprovalOn: false, aclsExternallyManagedOn: true, aclsExternalLink: `https://github.com/${repository}/blob/HEAD/${relative(workspaceRoot, import.meta.filename)}` }),
        dns: new DnsConfiguration('tailnet', {}, { retainOnDelete: true, aliases: [{ type: 'tailscale:index/dnsPreferences:DnsPreferences' }] }),
        deviceKeys: Array.sortWith(
            devices.filter(({ tags, isExternal }) => !isExternal && tags.some((tag) => serverTagSet.has(tag))),
            Struct.get('name'),
            Order.String,
        ).map(({ name, nodeId }) => new DeviceKey(name, { deviceId: nodeId, keyExpiryDisabled: true })),
        webhook: new Webhook('tailnet', { endpointUrl: webhookUrl, subscriptions: ['categoryTailnetManagement', 'categoryDeviceMisconfigurations'] }),
        services: services.map(({ name, svc, ports, deviceIds }) =>
            pipe(new Service(name, { name: svc, ports: ports.map(([protocol, port]) => `${protocol}${port}`), tags: [...serverTags] }), (service) => ({ service, approvals: deviceIds.map((deviceId) => new ServiceApproval(`${name}-${deviceId}`, { service: service.name, deviceId })) })),
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureTailnet };
