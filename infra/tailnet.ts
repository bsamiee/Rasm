import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { dynamic, interpolate, jsonStringify } from '@pulumi/pulumi';
import type { Input } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsersOutput, Service, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Array, Cause, Effect, Order, pipe, Record, Struct } from 'effect';
import type { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

const setServiceApproval = ({ service, deviceId }: Readonly<Record<'service' | 'deviceId', string>>, approved: boolean) =>
    Promise.all([import('effect'), import('effect/http')]).then(
        ([
            {
                Config,
                Effect: { flatMap, gen, provide, runPromise, succeed },
                Redacted,
                Schema,
            },
            { FetchHttpClient, HttpBody, HttpClient, HttpClientRequest, HttpClientResponse },
        ]) =>
            gen(function* () {
                const client = HttpClient.mapRequest(yield* HttpClient.HttpClient, HttpClientRequest.prependUrl('https://api.tailscale.com/api/v2'));
                const body = HttpBody.urlParams({ grant_type: 'client_credentials', client_id: yield* Config.NonEmptyString('TAILSCALE_OAUTH_CLIENT_ID'), client_secret: Redacted.value(yield* Config.Redacted('TAILSCALE_OAUTH_CLIENT_SECRET')) });
                const { access_token } = yield* client.post('/oauth/token', { body }).pipe(flatMap(HttpClientResponse.filterStatusOk), flatMap(HttpClientResponse.schemaBodyJson(Schema.Struct({ access_token: Schema.RedactedFromValue(Schema.NonEmptyString) }))));
                const response = yield* HttpClientRequest.post(`/tailnet/-/services/${service}/device/${deviceId}/approved`, { body: yield* HttpBody.json({ approved }) }).pipe(HttpClientRequest.bearerToken(access_token), client.execute);
                yield* !approved && response.status === 404 ? succeed(response) : HttpClientResponse.filterStatusOk(response);
            }).pipe(provide(FetchHttpClient.layer), runPromise),
    );
const serviceApprovals: dynamic.ResourceProvider<Parameters<typeof setServiceApproval>[0], Parameters<typeof setServiceApproval>[0]> = {
    create: (inputs) => setServiceApproval(inputs, true).then(() => ({ id: `${inputs.service}/${inputs.deviceId}`, outs: inputs })),
    delete: (_, outputs) => setServiceApproval(outputs, false),
};

// --- [MODELS] --------------------------------------------------------------------------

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
    const services = Record.collect(tailnetServices, (name, { ports, hosts }) => ({ name, svc: `svc:${name}`, ports, deviceIds: Array.getSomes(hosts.map((host) => Record.get(nodeIds, host))) }));
    const ownerLogins = getUsersOutput({ role: 'owner' }).apply(({ users = [] }) => users.map(Struct.get('loginName')));
    return {
        policy: new Acl('tailnet', {
            overwriteExistingContent: true,
            acl: interpolate`${jsonStringify(
                {
                    tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, []]),
                    autoApprovers: { exitNode: serverTags, services: Record.fromIterableWith(services, ({ svc }) => [svc, serverTags]) },
                    grants: [
                        { src: ['autogroup:member'], dst: ['*'], ip: ['*'] },
                        { src: serverTags, dst: ['*'], ip: ['*'] },
                        ...Array.match(services, { onEmpty: () => [], onNonEmpty: (declared) => [{ src: reachers, dst: declared.map(Struct.get('svc')), ip: ['*'] }] }),
                        { src: reachers, dst: serverTags, app: { 'tailscale.com/cap/relay': [] } },
                    ],
                    ssh: [{ action: 'accept', src: reachers, dst: serverTags, users: ['autogroup:nonroot', 'root'] }],
                    nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
                    tests: ownerLogins.apply((logins) => [
                        ...logins.map((src) => ({ src, accept: [...serverTags.flatMap((tag) => [`${tag}:22`, `${tag}:443`]), ...services.flatMap(({ svc, ports }) => ports.map(([, port]) => `${svc}:${port}`))] })),
                        ...serverTags.map((tag) => ({ src: tag, accept: [`${tag}:22`, `${tag}:443`, `${tag}:${tangPort}`, ...logins.map((login) => `${login}:22`)] })),
                    ]),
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
