import { join, relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { AccountToken, DnsRecord, getAccountApiTokenPermissionGroupsListOutput, getZeroTrustOrganizationOutput, getZoneOutput, R2Bucket, R2BucketLifecycle, R2CustomDomain, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization, ZoneDnssec } from '@pulumi/cloudflare';
import { iam, projects, serviceaccount } from '@pulumi/gcp';
import github from '@pulumi/github';
import { getItem, getVault, Item, type ItemArgs, Provider } from '@pulumi/onepassword';
import { getOrganization, getProject, type Input, interpolate, type Output, jsonStringify, StackReference, secret } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsConfiguration, getDevices, getUsers, TailnetSettings, Webhook as TailnetWebhook } from '@pulumi/tailscale';
import { Config, Environment, getSecretsOutput, Project, Secret, SecretsSyncGithubActions, type SecretsSyncGithubActionsArgs, ServiceToken, Webhook } from '@pulumi/doppler';
import { R2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Array, Data, Duration, Effect, FileSystem, Option, Record, Schema, Struct } from 'effect';
import { InfraError } from '#/errors';
import { Fleet } from '#/fleet';

// --- [CONSTANTS] -----------------------------------------------------------------------

const baseSettings = {
    hasIssues: true,
    allowMergeCommit: false,
    allowUpdateBranch: true,
    deleteBranchOnMerge: true,
    squashMergeCommitTitle: 'PR_TITLE',
    squashMergeCommitMessage: 'PR_BODY',
} as const;
const mainBranch = { branchPattern: 'main' } as const;
// Hooks app's production hosting stack and the route its Tailscale receiver mounts
const tailnetReceiver = { stack: 'hooks.cloudflare', path: '/tailscale' } as const;
const identities = {
    release: { accountId: 'chrome-web-store', displayName: 'Chrome Web Store publishing', roles: [], variables: { CHROME_WEB_STORE_PUBLISHER: 'ead12e33-919c-497e-b162-59d21db1294a' } },
    deploy: { accountId: 'deploy', displayName: 'Stack deploys', roles: ['roles/browser', 'roles/serviceusage.serviceUsageAdmin', 'roles/iam.workloadIdentityPoolAdmin', 'roles/iam.serviceAccountAdmin'], variables: {} },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, description: Schema.NonEmptyString, repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+https://github.com/', Schema.NonEmptyString, '/', Schema.NonEmptyString, '.git']) }) }));
const Feed = Schema.TemplateLiteralParser(['SPARKLE_FEED_URL = ', Schema.URLFromString]);
const Policy = Schema.fromJsonString(Schema.Struct({ bindings: Schema.Struct({ role: Schema.String, members: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) }));
const Pins = Schema.Struct({ PINS_APP_CLIENT_ID: Schema.NonEmptyString, PINS_APP_PRIVATE_KEY: Schema.NonEmptyString });
const CiRunnersJson = Schema.fromJsonString(Fleet.fields.ciRunners);

// --- [OPERATIONS] ----------------------------------------------------------------------

const abortUploads = (age: Duration.Duration) => ({
    id: 'abort-incomplete-multipart-uploads',
    enabled: true,
    conditions: { prefix: '' },
    abortMultipartUploadsTransition: { condition: { type: 'Age' as const, maxAge: Duration.toSeconds(age) } },
});
const expireObjects = (age: Duration.Duration) => ({
    id: `expire-${Duration.toDays(age)}d`,
    enabled: true,
    conditions: { prefix: '' },
    deleteObjectsTransition: { condition: { type: 'Age' as const, maxAge: Duration.toSeconds(age) } },
});

const managed = <E extends string, D extends string>(
    name: string,
    {
        description,
        project,
        secrets = description,
        configs,
        branches = {},
        deployments,
    }: {
        readonly description: string;
        readonly project: string;
        readonly secrets?: string;
        readonly configs: readonly E[];
        readonly branches?: Readonly<Record<string, E>>;
        readonly deployments: Record.ReadonlyRecord<D, { readonly branchPattern: string } | { readonly tagPattern: string }>;
    },
) => {
    const {
        name: repository,
        fullName,
        repoId,
    } = new github.Repository(
        name,
        {
            name,
            description,
            visibility: 'public',
            ...baseSettings,
            securityAndAnalysis: { secretScanning: { status: 'disabled' }, secretScanningPushProtection: { status: 'disabled' } },
        },
        { protect: true },
    );
    const alerts = new github.RepositoryVulnerabilityAlerts(`${name}-vulnerability-alerts`, { repository, enabled: false }).enabled;
    const workflowPermissions = new github.WorkflowRepositoryPermissions(`${name}-workflow-permissions`, {
        repository,
        defaultWorkflowPermissions: 'read',
        canApprovePullRequestReviews: true,
    }).defaultWorkflowPermissions;
    const doppler = new Project(project, { name: project, description: secrets }, { protect: true }).name;
    const held = Record.map(Struct.Record(configs, undefined), (_, slug) => new Environment(`${project}-${slug}`, { project: doppler, slug, name: slug }, { protect: true }).slug);
    const branched = Record.map(branches, (environment, branch) => new Config(`${project}-${branch}`, { project: doppler, environment: held[environment], name: branch }, { protect: true, aliases: [{ type: 'doppler:index/branchConfig:BranchConfig' }] }).name);
    const environments = Record.map(deployments, (policy, environment) => {
        const created = new github.RepositoryEnvironment(`${name}-${environment}`, {
            repository,
            environment,
            deploymentBranchPolicy: { protectedBranches: false, customBranchPolicies: true },
        });
        const [suffix, field] = 'tagPattern' in policy ? (['tag', 'tagPattern'] as const) : ([policy.branchPattern, 'branchPattern'] as const);
        const rule = new github.RepositoryEnvironmentDeploymentPolicy(`${name}-${environment}-${suffix}`, {
            repository,
            environment: created.environment,
            ...policy,
        });
        return { environment: created.environment, pattern: rule[field] };
    });
    return { name, project, repository, fullName, repoId, alerts, workflowPermissions, doppler, held, branched, environments };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

class Repository extends Data.Class<{
    readonly project: string;
    readonly description: string;
    readonly name: string;
    readonly feed: { readonly domain: string; readonly zone: string };
    readonly fleet: Fleet;
}> {
    // --- [IDENTITY]

    static readonly configs = ['dev', 'ci', 'release', 'deploy'] as const;
    static readonly secrets = ['GITHUB_TOKEN', 'NIX_CACHE_SIGNING_KEY', 'OP_SERVICE_ACCOUNT_TOKEN'] as const;
    static readonly read = Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const sparkle = '.config/xcode/app.xcconfig';
        const [manifest, xcconfig, fleet] = yield* Effect.all([Effect.flatMap(fs.readFileString(join(workspaceRoot, 'package.json')), Schema.decodeEffect(Manifest)), fs.readFileString(join(workspaceRoot, sparkle)), Fleet.read], { concurrency: 'unbounded' });
        const [, { hostname }] = yield* Effect.fromOption(
            Array.findFirst(xcconfig.split(/\r?\n/u), (line) => Schema.decodeUnknownOption(Feed)(line.replace('/$()/', '//'))),
            () => InfraError.of({ _tag: 'Missing' }, `${sparkle}: SPARKLE_FEED_URL`),
        );
        return new Repository({ project: manifest.name, description: manifest.description, name: manifest.repository.url[3], feed: { domain: hostname, zone: hostname.split('.').slice(1).join('.') }, fleet });
    });

    // --- [STACK]

    stack({ GITHUB_TOKEN: token, NIX_CACHE_SIGNING_KEY: signingKey, OP_SERVICE_ACCOUNT_TOKEN: serviceAccountToken }: Readonly<Record<(typeof Repository.secrets)[number], string>>) {
        const {
            name,
            project,
            description,
            feed,
            fleet: {
                domain,
                platform: platformName,
                cloudflare: { accountId, buckets },
                hosts,
                runners,
                serverTags,
                tokenVault,
                secrets,
                nxCache,
                ciRunners,
                repositories,
            },
        } = this;
        const cloud = [project, 'release' satisfies (typeof Repository.configs)[number]].join('-');
        const repositoryNames = { rasm: name, platform: platformName, zirbana: 'zirbana' } as const;
        // Doppler scopes come from the platform's repository rows
        const scopes = Effect.all(
            Record.map(repositoryNames, (repository) =>
                Effect.fromOption(
                    Option.flatMap(Record.get(repositories, repository), ({ doppler }) => Option.fromNullishOr(doppler)),
                    () => InfraError.of({ _tag: 'Missing' }, `${repository} Doppler scope`),
                ),
            ),
        );
        // Items a hand step created join state by title instead of duplicating it
        const tokens = Effect.gen(function* () {
            const provider = new Provider('tokens', { serviceAccountToken: secret(serviceAccountToken) });
            const { uuid: vault } = yield* Effect.tryPromise({ try: () => getVault({ name: tokenVault }, { provider }), catch: InfraError.from({ _tag: 'Missing' }, tokenVault) });
            const held = yield* Effect.all(Record.map(secrets, ({ item }) => Effect.option(Effect.tryPromise(() => getItem({ vault, title: item }, { provider })))));
            return { provider, vault, held: Record.map(held, Option.map(Struct.get('id'))) };
        });
        const program = Effect.all([Schema.encodeEffect(CiRunnersJson)(ciRunners), Effect.tryPromise({ try: () => getDevices(), catch: InfraError.from({ _tag: 'Missing' }, 'tailnet devices') }), Effect.tryPromise({ try: () => getUsers({ role: 'owner' }), catch: InfraError.from({ _tag: 'Missing' }, 'tailnet owner') }), scopes, tokens]).pipe(
            Effect.map(([runnersJson, { devices = [] }, { users = [] }, scope, { provider: onePassword, vault, held: adoptable }]) => {
                const organization = getZeroTrustOrganizationOutput({ accountId });
                const rasm = managed(name, {
                    description,
                    project: scope.rasm.project,
                    configs: Repository.configs,
                    deployments: {
                        release: mainBranch,
                        deploy: mainBranch,
                    },
                });
                const { repository, fullName, repoId, alerts, workflowPermissions, doppler, held, environments } = rasm;
                // Deploy environment reads its config through a token the stack mints
                const deployReader = new ServiceToken(`${project}-deploy-github`, { project: doppler, config: held.deploy, name: 'github-actions', access: 'read' });
                const synced = { integration: '51df65fc-7097-4d4d-a4ca-308ce2a5918a', project: doppler, syncTarget: 'repo', repoName: repository, deleteBehavior: 'delete_from_target' };
                const sync = (key: string, args: SecretsSyncGithubActionsArgs) => new SecretsSyncGithubActions(key, args, { aliases: [{ type: 'doppler:secretsSync/githubActions:GithubActions' }] }).config;
                const bucket = new R2Bucket(`${name}-updates`, { accountId, name: `${name.toLowerCase()}-updates` }, { protect: true });
                const { endpoint, accessKeyId, secretAccessKey } = R2Credentials(`${name}-updates-r2`, { buckets: [bucket], access: ['Read', 'Write'], title: `${name} updates R2` });
                const feedSecrets = Record.map({ RCLONE_S3_ACCESS_KEY_ID: accessKeyId, RCLONE_S3_SECRET_ACCESS_KEY: secretAccessKey }, (value, secretName) => new Secret(`${name}-updates-${secretName}`, { project: doppler, config: held.release, name: secretName, value }).name);
                const policy = {
                    tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, []]),
                    autoApprovers: { exitNode: [...serverTags] },
                    grants: [
                        { src: ['autogroup:member'], dst: ['*'], ip: ['*'] },
                        { src: [...serverTags], dst: [...serverTags], ip: ['tcp:443', 'udp:443'] },
                        // Public-uplink servers relay for NATed members and servers, and are reached directly themselves
                        { src: ['autogroup:member', ...serverTags], dst: [...serverTags], app: { 'tailscale.com/cap/relay': [] } },
                    ],
                    ssh: [{ action: 'accept', src: ['autogroup:member'], dst: [...serverTags], users: ['autogroup:nonroot', 'root'] }],
                    nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
                    // Control rejects a policy that breaks owner SSH and HTTPS to servers, or opens server-to-server SSH that remote builds rely on being closed
                    tests: [...users.map(({ loginName }) => ({ src: loginName, accept: serverTags.flatMap((tag) => [`${tag}:22`, `${tag}:443`]) })), ...serverTags.map((tag) => ({ src: tag, accept: [`${tag}:443`], deny: [`${tag}:22`] }))],
                    sshTests: users.map(({ loginName }) => ({ src: loginName, dst: [...serverTags], accept: ['root'] })),
                };
                const tailnet = new Acl('tailnet', { acl: interpolate`${jsonStringify(policy, undefined, '\t')}\n`, overwriteExistingContent: true });
                const personal = Record.fromIterableWith(
                    Array.filter(devices, ({ tags, isExternal }) => tags.length === 0 && !isExternal),
                    ({ name: device, nodeId }) => [device, new DeviceKey(device, { deviceId: nodeId, keyExpiryDisabled: true }).keyExpiryDisabled],
                );
                const apis = ['serviceusage', 'cloudresourcemanager', 'iam', 'iamcredentials', 'sts', 'chromewebstore'].map((api) => new projects.Service(`${cloud}-${api}`, { project: cloud, service: `${api}.googleapis.com`, disableOnDestroy: false }));
                const pool = new iam.WorkloadIdentityPool(`${cloud}-github`, { project: cloud, workloadIdentityPoolId: 'github', displayName: 'GitHub Actions' }, { dependsOn: apis });
                const issuer = new iam.WorkloadIdentityPoolProvider(`${cloud}-github`, {
                    project: cloud,
                    workloadIdentityPoolId: pool.workloadIdentityPoolId,
                    workloadIdentityPoolProviderId: 'github',
                    displayName: name,
                    attributeMapping: { 'google.subject': 'assertion.sub', 'attribute.environment': 'assertion.environment' },
                    attributeCondition: interpolate`assertion.repository_id == '${repoId}'`,
                    oidc: { issuerUri: 'https://token.actions.githubusercontent.com' },
                });
                const published = { release: { SPARKLE_FEED_BUCKET: bucket.name, RCLONE_S3_ENDPOINT: endpoint.origin }, deploy: {} };
                const federated = Record.map(identities, ({ accountId: id, displayName, roles, variables }, environment) => {
                    const account = new serviceaccount.Account(`${cloud}-${id}`, { project: cloud, accountId: id, displayName }, { dependsOn: apis });
                    return {
                        account: account.name,
                        federation: new serviceaccount.IAMMember(`${cloud}-${id}-github`, { serviceAccountId: account.name, role: 'roles/iam.workloadIdentityUser', member: interpolate`principalSet://iam.googleapis.com/${pool.name}/attribute.environment/${environments[environment].environment}` }).member,
                        roles: roles.map((role) => new projects.IAMMember(`${cloud}-${id}-${role}`, { project: cloud, role, member: account.member }).role),
                        variables: Record.map<string, Input<string>, Output<string>>(
                            { ...variables, ...published[environment], GOOGLE_WORKLOAD_IDENTITY_PROVIDER: issuer.name, GOOGLE_SERVICE_ACCOUNT: account.email },
                            (value, variableName) => new github.ActionsEnvironmentVariable(`${name}-${environment}-${variableName}`, { repository, environment: environments[environment].environment, variableName, value }).value,
                        ),
                    };
                });
                const platform = managed(platformName, {
                    description: 'My Nix based repo for nix-darwin configuration, dotfiles, and more',
                    project: scope.platform.project,
                    secrets: 'macOS machine and Home Manager toolchain secrets',
                    configs: ['dev', 'ci'],
                    branches: { [scope.platform.config]: 'dev' },
                    deployments: { pins: mainBranch },
                });
                const zirbana = managed(repositoryNames.zirbana, {
                    description: 'Declare whole backends: machines, networking, parts, apps, daemons, workers',
                    project: scope.zirbana.project,
                    secrets: 'Zirbana development and CI secrets',
                    configs: ['dev', 'ci'],
                    deployments: {
                        pins: mainBranch,
                        registry: mainBranch,
                        release: { tagPattern: 'v*' },
                    },
                });
                const { zoneId } = getZoneOutput({ filter: { name: domain } });
                const fleet = Record.mapEntries(hosts, ({ records, cnames }, label) => {
                    const host = `${label}.${domain}`;
                    return [
                        host,
                        {
                            addresses: Record.toEntries(records).flatMap(([type, contents]) => contents.map((content, index) => new DnsRecord(`${host}/${content}`, { zoneId, name: host, type, content, ttl: 1, proxied: false }, { aliases: type === 'A' && index === 0 ? [{ name: host }] : [] }).content)),
                            cnames: cnames.map((cname) => new DnsRecord(cname, { zoneId, name: cname, type: 'CNAME', content: host, ttl: 1, proxied: false }).name),
                        },
                    ];
                });
                const stored = (row: keyof typeof secrets, args: Omit<ItemArgs, 'vault' | 'title'>) =>
                    new Item(secrets[row].item, { vault, title: secrets[row].item, ...args }, { provider: onePassword, ...Option.match(adoptable[row], { onNone: () => ({}), onSome: (id) => ({ import: id }) }) }).title;
                const vaulted = (row: keyof typeof secrets, keys: ReturnType<typeof R2Credentials>) => stored(row, { category: 'login', username: keys.accessKeyId, password: keys.secretAccessKey, url: keys.endpoint.origin });
                // Protected cache store, adopted when created outside state
                const store = (bucket: string) => new R2Bucket(bucket, { accountId, name: bucket }, { protect: true, import: `${accountId}/${bucket}/default` });
                const dnssec = new ZoneDnssec(domain, { zoneId, status: 'active' }).status;
                // Zone token for ACME DNS-01 on the servers
                const zoneScope = 'com.cloudflare.api.account.zone';
                const dnsToken = new AccountToken(secrets.CLOUDFLARE_DNS_TOKEN.item, {
                    accountId,
                    name: `${domain} DNS edit`,
                    policies: [
                        {
                            effect: 'allow',
                            permissionGroups: getAccountApiTokenPermissionGroupsListOutput({ accountId, scope: zoneScope }).results.apply((groups) => groups.filter(({ name: group }) => ['DNS Write', 'Zone Read'].includes(group)).map(({ id }) => ({ id }))),
                            resources: jsonStringify(zoneId.apply((id) => ({ [`${zoneScope}.${id}`]: '*' }))),
                        },
                    ],
                });
                const dnsItem = stored('CLOUDFLARE_DNS_TOKEN', { category: 'password', password: dnsToken.value });
                // Hooks receiver takes every event type its payload schema decodes; Tailscale issues the signing secret
                const tailnetEvents = new TailnetWebhook('hooks', {
                    endpointUrl: new StackReference(`${getOrganization()}/${getProject()}/${tailnetReceiver.stack}`).requireOutput('url').apply((url) => new URL(tailnetReceiver.path, String(url)).href),
                    subscriptions: Record.values(Tailscale.payload.value.cases)
                        .flatMap(({ fields: { type } }) => ('literals' in type ? [...type.literals] : 'literal' in type ? [type.literal] : []))
                        .filter((event) => event !== 'test'),
                });
                const receiver = {
                    item: stored('TAILSCALE_WEBHOOK_SECRET', { category: 'password', password: tailnetEvents.secret }),
                    binding: new Secret(`${project}-deploy-${secrets.TAILSCALE_WEBHOOK_SECRET.item}`, { project: doppler, config: held.deploy, name: secrets.TAILSCALE_WEBHOOK_SECRET.item, value: tailnetEvents.secret }).name,
                };
                const nixCacheBucket = store(buckets.nixCache);
                const nixCacheKeys = R2Credentials(`${buckets.nixCache}-r2`, { buckets: [nixCacheBucket], access: ['Read', 'Write'], title: `${buckets.nixCache} R2` });
                const ciSecrets = { NIX_CACHE_R2_ACCESS_KEY: nixCacheKeys.accessKeyId, NIX_CACHE_R2_SECRET_KEY: nixCacheKeys.secretAccessKey, NIX_CACHE_SIGNING_KEY: secret(signingKey) };
                const nixCache = {
                    bucket: nixCacheBucket.name,
                    lifecycle: new R2BucketLifecycle(`${buckets.nixCache}-lifecycle`, { accountId, bucketName: nixCacheBucket.name, rules: [abortUploads(Duration.days(2))] }).id,
                    endpoint: nixCacheKeys.endpoint.origin,
                    item: vaulted('NIX_CACHE_R2_ACCESS_KEY', nixCacheKeys),
                    repositories: Record.fromIterableWith(
                        [platform, rasm, zirbana],
                        ({ project: key, repository: target }) => [
                            key,
                            {
                                secrets: Record.map(ciSecrets, (value, secretName) => new github.ActionsSecret(`${key}-${secretName}`, { repository: target, secretName, value }).secretName),
                                runners: new github.ActionsVariable(`${key}-CI_RUNNERS`, { repository: target, variableName: 'CI_RUNNERS', value: runnersJson }).variableName,
                            },
                        ],
                    ),
                };
                const nxCacheBucket = store(buckets.nxCache);
                const nxCacheKeys = R2Credentials(`${buckets.nxCache}-r2`, { buckets: [nxCacheBucket], access: ['Read', 'Write'], title: `${buckets.nxCache} R2` });
                const nxCacheStore = {
                    bucket: nxCacheBucket.name,
                    lifecycle: new R2BucketLifecycle(`${buckets.nxCache}-lifecycle`, { accountId, bucketName: nxCacheBucket.name, rules: [abortUploads(Duration.days(1)), expireObjects(Duration.days(30))] }).id,
                    endpoint: nxCacheKeys.endpoint.origin,
                    item: vaulted('NX_CACHE_S3_ACCESS_KEY', nxCacheKeys),
                };
                const runnerTemps = Record.map(
                    Record.filter(runners, (runner) => runner.repository === name),
                    ({ tempDir }, runner) => new github.ActionsVariable(`${runner}-runner-temp`, { repository, variableName: `${runner.toUpperCase()}_RUNNER_TEMP`, value: tempDir }).variableName,
                );
                const nxCacheServer = new github.ActionsVariable(`${project}-NX_SELF_HOSTED_REMOTE_CACHE_SERVER`, { repository, variableName: 'NX_SELF_HOSTED_REMOTE_CACHE_SERVER', value: nxCache }).variableName;
                const cacheBucket = new R2Bucket('ci-cache', { accountId, name: 'ci-cache', forceDestroy: true });
                const { endpoint: cacheEndpoint, accessKeyId: cacheKey, secretAccessKey: cacheSecret } = R2Credentials('ci-cache-r2', { buckets: [cacheBucket], access: ['Read', 'Write'], title: 'ci-cache R2' });
                const cache = {
                    bucket: cacheBucket.name,
                    lifecycle: new R2BucketLifecycle('ci-cache-lifecycle', {
                        accountId,
                        bucketName: cacheBucket.name,
                        rules: [abortUploads(Duration.days(1)), expireObjects(Duration.days(14))],
                    }).id,
                    secrets: {
                        zirbana: Record.map({ AWS_ACCESS_KEY_ID: cacheKey, AWS_SECRET_ACCESS_KEY: cacheSecret }, (value, secretName) => new Secret(`${zirbana.project}-ci-cache-${secretName}`, { project: zirbana.doppler, config: zirbana.held.ci, name: secretName, value }).name),
                    },
                    variables: {
                        zirbana: Record.map(
                            { RUNS_ON_S3_BUCKET_CACHE: cacheBucket.name, RUNS_ON_S3_BUCKET_ENDPOINT: cacheEndpoint.origin, RUNS_ON_S3_FORCE_PATH_STYLE: 'true', AWS_REGION: 'auto' },
                            (value, variableName) => new github.ActionsVariable(`${zirbana.name}-cargo-${variableName}`, { repository: zirbana.repository, variableName, value }).variableName,
                        ),
                    },
                };
                const owners = projects.getIamPolicyOutput({ project: cloud }, { dependsOn: apis }).policyData.apply(Schema.decodeUnknownPromise(Policy));
                const pins = getSecretsOutput({ project: platform.doppler, config: platform.held.ci }).map.apply(Schema.decodeUnknownPromise(Pins));
                const syncPins = (targetRepo: Input<string>, environment: Input<string>, key: string) =>
                    Record.map(
                        Struct.Record(Struct.keys(Pins.fields), undefined),
                        (_, secretName) =>
                            new github.ActionsEnvironmentSecret(`${key}-pins-${secretName}`, {
                                repository: targetRepo,
                                environment,
                                secretName,
                                value: secret(pins.apply(Struct.get(secretName))),
                            }).secretName,
                    );
                return {
                    repository: fullName,
                    adopted: {
                        platform: {
                            ...platform,
                            configs: { pins: syncPins(platform.repository, platform.environments.pins.environment, platform.project) },
                            environments: Record.map(platform.environments, Struct.get('pattern')),
                        },
                        zirbana: {
                            ...zirbana,
                            configs: {
                                ci: sync(`${zirbana.project}-ci`, { ...synced, project: zirbana.doppler, repoName: zirbana.repository, config: zirbana.held.ci }),
                                pins: syncPins(zirbana.repository, zirbana.environments.pins.environment, zirbana.project),
                            },
                            environments: Record.map(zirbana.environments, Struct.get('pattern')),
                        },
                    },
                    configs: {
                        ci: sync(`${project}-ci`, { ...synced, config: held.ci }),
                        release: sync(`${project}-release`, { ...synced, config: held.release, environmentName: environments.release.environment }),
                        reader: new github.ActionsEnvironmentSecret(`${name}-deploy-DOPPLER_TOKEN`, { repository, environment: environments.deploy.environment, secretName: 'DOPPLER_TOKEN', value: deployReader.key }).secretName,
                        dispatch: new Webhook(`${project}-deploy`, { project: doppler, url: interpolate`https://api.github.com/repos/${fullName}/dispatches`, authentication: { type: 'Bearer', token: secret(token) }, payload: '{"event_type":"deploy"}', enabledConfigs: [held.deploy] }).slug,
                    },
                    environments: Record.map(environments, Struct.get('pattern')),
                    feed: new R2CustomDomain(feed.domain, { accountId, bucketName: bucket.name, domain: feed.domain, enabled: true, zoneId: feed.zone === domain ? zoneId : getZoneOutput({ filter: { name: feed.zone } }).zoneId }).domain,
                    feedSecrets,
                    fleet,
                    dnsToken: dnsItem,
                    dnssec,
                    receiver,
                    nixCache,
                    runnerTemps,
                    nxCacheServer,
                    nxCacheStore,
                    cargoCache: cache,
                    alerts,
                    workflowPermissions,
                    tailnet: tailnet.id,
                    personal,
                    updates: new TailnetSettings('tailnet', { devicesApprovalOn: false, devicesAutoUpdatesOn: true, httpsEnabled: true, usersApprovalOn: false, aclsExternallyManagedOn: true, aclsExternalLink: interpolate`https://github.com/${fullName}/blob/HEAD/${relative(workspaceRoot, import.meta.filename)}` }).devicesAutoUpdatesOn,
                    // Whole DNS configuration at defaults: MagicDNS on, no override resolvers or split domains, so tailscale0 never becomes a host's default DNS route
                    magicDns: new DnsConfiguration('tailnet', {}, { retainOnDelete: true, aliases: [{ type: 'tailscale:index/dnsPreferences:DnsPreferences' }] }).magicDns,
                    assets: new github.Repository(`${name}-Assets`, { name: `${name}-Assets`, description: `Binary assets ${name} holds as a private submodule`, visibility: 'private', ...Struct.pick(baseSettings, ['allowMergeCommit', 'deleteBranchOnMerge']) }, { protect: true }).fullName,
                    access: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true, aliases: [{ name: organization.name }] }).authDomain,
                    google: {
                        ...federated,
                        impersonation: new serviceaccount.IAMBinding(`${cloud}-${identities.release.accountId}-owners`, {
                            serviceAccountId: federated.release.account,
                            role: 'roles/iam.serviceAccountTokenCreator',
                            members: owners.apply(({ bindings = [] }) => bindings.filter(({ role }) => role === 'roles/owner').flatMap(Struct.get('members'))),
                        }).members,
                    },
                    identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true, aliases: [{ name: interpolate`${organization.name}-onetimepin` }] }).id,
                };
            }),
        );
        return { program, GOOGLE_PROJECT: cloud };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Repository };
