import { relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { type Input, interpolate, jsonStringify } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsers, TailnetSettings, Webhook } from '@pulumi/tailscale';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Array, Effect, Record } from 'effect';
import { InfraError } from '#/errors';
import type { Fleet } from '#/fleet';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tailnet = Effect.fnUntraced(function* ({ serverTags, repository, receiver }: { readonly serverTags: Fleet['serverTags']; readonly repository: Input<string>; readonly receiver: Input<string> }) {
    const [{ devices = [] }, { users = [] }] = yield* Effect.all([Effect.tryPromise({ try: () => getDevices(), catch: InfraError.from({ _tag: 'Missing' }, 'tailnet devices') }), Effect.tryPromise({ try: () => getUsers({ role: 'owner' }), catch: InfraError.from({ _tag: 'Missing' }, 'tailnet owner') })], {
        concurrency: 'unbounded',
    });
    const policy = {
        tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, []]),
        autoApprovers: { exitNode: [...serverTags] },
        grants: [
            { src: ['autogroup:member'], dst: ['*'], ip: ['*'] },
            { src: [...serverTags], dst: [...serverTags], ip: ['tcp:443', 'udp:443'] },
            { src: ['autogroup:member', ...serverTags], dst: [...serverTags], app: { 'tailscale.com/cap/relay': [] } },
        ],
        ssh: [{ action: 'accept', src: ['autogroup:member'], dst: [...serverTags], users: ['autogroup:nonroot', 'root'] }],
        nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
        tests: [...users.map(({ loginName }) => ({ src: loginName, accept: serverTags.flatMap((tag) => [`${tag}:22`, `${tag}:443`]) })), ...serverTags.map((tag) => ({ src: tag, accept: [`${tag}:443`], deny: [`${tag}:22`] }))],
        sshTests: users.map(({ loginName }) => ({ src: loginName, dst: [...serverTags], accept: ['root'] })),
    };
    const events = new Webhook('tailnet', {
        endpointUrl: receiver,
        subscriptions: Record.values(Tailscale.payload.value.cases)
            .flatMap(({ fields: { type } }) => ('literals' in type ? [...type.literals] : 'literal' in type ? [type.literal] : []))
            .filter((event) => event !== 'test'),
    });
    return {
        policy: new Acl('tailnet', { acl: interpolate`${jsonStringify(policy, undefined, '\t')}\n`, overwriteExistingContent: true }).id,
        settings: new TailnetSettings('tailnet', { devicesApprovalOn: false, devicesAutoUpdatesOn: true, httpsEnabled: true, usersApprovalOn: false, aclsExternallyManagedOn: true, aclsExternalLink: interpolate`https://github.com/${repository}/blob/HEAD/${relative(workspaceRoot, import.meta.filename)}` }).id,
        dns: new DnsConfiguration('tailnet', {}, { retainOnDelete: true, aliases: [{ type: 'tailscale:index/dnsPreferences:DnsPreferences' }] }).id,
        personal: Record.fromIterableWith(
            Array.filter(devices, ({ tags, isExternal }) => tags.length === 0 && !isExternal),
            ({ name, nodeId }) => [name, new DeviceKey(name, { deviceId: nodeId, keyExpiryDisabled: true }).id],
        ),
        secret: events.secret,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tailnet };
