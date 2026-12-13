import { join, relative } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { DnsRecord, getZeroTrustOrganizationOutput, getZoneOutput, R2Bucket, R2BucketLifecycle, R2CustomDomain, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization } from '@pulumi/cloudflare';
import { iam, projects, serviceaccount } from '@pulumi/gcp';
import github from '@pulumi/github';
import { getVaultOutput, Item, Provider as OnePassword } from '@pulumi/onepassword';
import { type Input, interpolate, type Output, jsonStringify, secret } from '@pulumi/pulumi';
import { Acl, DeviceKey, DnsPreferences, getDevices, TailnetSettings } from '@pulumi/tailscale';
import { Config, Environment, getSecretsOutput, Project, Secret, SecretsSyncGithubActions, type SecretsSyncGithubActionsArgs, Webhook } from '@pulumi/doppler';
import { run } from '@rasm/process/child/run';
import { R2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Array, Data, Duration, Effect, FileSystem, Option, Record, Schema, Struct } from 'effect';
import { InfraError } from '#/errors';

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
const identities = {
    release: { accountId: 'chrome-web-store', displayName: 'Chrome Web Store publishing', roles: [], variables: { CHROME_WEB_STORE_PUBLISHER: 'ead12e33-919c-497e-b162-59d21db1294a' } },
    deploy: { accountId: 'deploy', displayName: 'Stack deploys', roles: ['roles/browser', 'roles/serviceusage.serviceUsageAdmin', 'roles/iam.workloadIdentityPoolAdmin', 'roles/iam.serviceAccountAdmin'], variables: {} },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, description: Schema.NonEmptyString, repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+https://github.com/', Schema.NonEmptyString, '/', Schema.NonEmptyString, '.git']) }) }));
const Feed = Schema.TemplateLiteralParser(['SPARKLE_FEED_URL = ', Schema.URLFromString]);
const Policy = Schema.fromJsonString(Schema.Struct({ bindings: Schema.Struct({ role: Schema.String, members: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) }));
const Pins = Schema.Struct({ PINS_APP_CLIENT_ID: Schema.NonEmptyString, PINS_APP_PRIVATE_KEY: Schema.NonEmptyString });
const Doppler = Schema.Struct({ project: Schema.NonEmptyString, config: Schema.NonEmptyString });
const CiRunners = Schema.Record(Schema.NonEmptyString, Schema.Struct({ runner: Schema.NonEmptyString, timeout: Schema.Int }));
const CiRunnersJson = Schema.fromJsonString(CiRunners);
const Fleet = Schema.fromJsonString(
    Schema.Struct({
        domain: Schema.NonEmptyString,
        hosts: Schema.Record(Schema.NonEmptyString, Schema.Struct({ records: Schema.Struct(Struct.Record(['A', 'AAAA'], Schema.Array(Schema.NonEmptyString))), cnames: Schema.Array(Schema.NonEmptyString) })),
        runners: Schema.Record(Schema.NonEmptyString, Schema.Struct({ repository: Schema.NonEmptyString, tempDir: Schema.NonEmptyString })),
        serverTags: Schema.NonEmptyArray(Schema.NonEmptyString),
        tokenVault: Schema.NonEmptyString,
        nxCache: Schema.NonEmptyString,
        ciRunners: CiRunners,
        ciRepositories: Schema.StructWithRest(Schema.Struct({ Parametric_Forge: Schema.Struct({ doppler: Doppler }) }), [Schema.Record(Schema.NonEmptyString, Schema.Struct({ doppler: Schema.NullOr(Doppler) }))]),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readFleet = Effect.flatMap(run(['nix', 'eval', '--no-update-lock-file', '--inputs-from', '.', '--json', 'platform#lib.infrastructure'], { cwd: workspaceRoot }), ({ stdout }) => Schema.decodeEffect(Fleet)(stdout));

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
    readonly fleet: typeof Fleet.Type;
}> {
    // --- [IDENTITY]

    static readonly configs = ['dev', 'ci', 'release', 'deploy'] as const;
    static readonly secrets = ['CLOUDFLARE_ACCOUNT_ID', 'GITHUB_TOKEN', 'NIX_CACHE_SIGNING_KEY', 'OP_SERVICE_ACCOUNT_TOKEN'] as const;
    static readonly read = Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const sparkle = '.config/xcode/sparkle.xcconfig';
        const [manifest, xcconfig, fleet] = yield* Effect.all([Effect.flatMap(fs.readFileString(join(workspaceRoot, 'package.json')), Schema.decodeEffect(Manifest)), fs.readFileString(join(workspaceRoot, sparkle)), readFleet], { concurrency: 'unbounded' });
        const [, { hostname }] = yield* Effect.fromOption(
            Array.findFirst(xcconfig.split(/\r?\n/u), (line) => Schema.decodeUnknownOption(Feed)(line.replace('/$()/', '//'))),
            () => InfraError.of({ _tag: 'Missing' }, `${sparkle}: SPARKLE_FEED_URL`),
        );
        return new Repository({ project: manifest.name, description: manifest.description, name: manifest.repository.url[3], feed: { domain: hostname, zone: hostname.split('.').slice(1).join('.') }, fleet });
    });

    // --- [STACK]

    stack({ CLOUDFLARE_ACCOUNT_ID: accountId, GITHUB_TOKEN: token, NIX_CACHE_SIGNING_KEY: signingKey, OP_SERVICE_ACCOUNT_TOKEN: serviceAccountToken }: Readonly<Record<(typeof Repository.secrets)[number], string>>) {
        const {
            name,
            project,
            description,
            feed,
            fleet: { domain, hosts, runners, serverTags, tokenVault, nxCache, ciRunners, ciRepositories },
        } = this;
        const cloud = [project, 'release' satisfies (typeof Repository.configs)[number]].join('-');
        const program = Effect.all([Schema.encodeEffect(CiRunnersJson)(ciRunners), Effect.tryPromise({ try: () => getDevices(), catch: InfraError.from({ _tag: 'Missing' }, 'tailnet devices') })]).pipe(
            Effect.map(([runnersJson, { devices = [] }]) => {
                const organization = getZeroTrustOrganizationOutput({ accountId });
                const rasm = managed(name, {
                    description,
                    project,
                    configs: Repository.configs,
                    deployments: {
                        release: mainBranch,
                        deploy: mainBranch,
                    },
                });
                const { repository, fullName, repoId, alerts, workflowPermissions, doppler, held, environments } = rasm;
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
                        { src: [...serverTags], dst: [...serverTags], app: { 'tailscale.com/cap/relay': [] } },
                    ],
                    ssh: [{ action: 'accept', src: ['autogroup:member'], dst: [...serverTags], users: ['autogroup:nonroot', 'root'] }],
                    nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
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
                const forge = managed('Parametric_Forge', {
                    description: 'My Nix based repo for nix-darwin configuration, dotfiles, and more',
                    project: ciRepositories.Parametric_Forge.doppler.project,
                    secrets: 'macOS machine and Home Manager toolchain secrets',
                    configs: ['dev', 'ci'],
                    branches: { [ciRepositories.Parametric_Forge.doppler.config]: 'dev' },
                    deployments: { pins: mainBranch },
                });
                const zirbana = managed('zirbana', {
                    description: 'Declare whole backends: machines, networking, parts, apps, daemons, workers',
                    project: 'zirbana',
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
                            addresses: Record.toEntries(records).flatMap(([type, contents]) => contents.map((content) => new DnsRecord(`${host}/${content}`, { zoneId, name: host, type, content, ttl: 1, proxied: false }).content)),
                            cnames: cnames.map((cname) => new DnsRecord(cname, { zoneId, name: cname, type: 'CNAME', content: host, ttl: 1, proxied: false }).name),
                        },
                    ];
                });
                const onePassword = new OnePassword('tokens', { serviceAccountToken: secret(serviceAccountToken) });
                const vault = getVaultOutput({ name: tokenVault }, { provider: onePassword }).uuid;
                const vaulted = (title: string, { endpoint, accessKeyId, secretAccessKey }: ReturnType<typeof R2Credentials>) => new Item(title, { vault, title, category: 'login', username: accessKeyId, password: secretAccessKey, url: endpoint.origin }, { provider: onePassword }).title;
                const nixCacheBucket = new R2Bucket('nix-cache', { accountId, name: 'nix-cache' }, { protect: true });
                const nixCacheKeys = R2Credentials('nix-cache-r2', { buckets: [nixCacheBucket], access: ['Read', 'Write'], title: 'nix-cache R2' });
                const ciSecrets = { NIX_CACHE_R2_ACCESS_KEY: nixCacheKeys.accessKeyId, NIX_CACHE_R2_SECRET_KEY: nixCacheKeys.secretAccessKey, NIX_CACHE_SIGNING_KEY: secret(signingKey) };
                const nixCache = {
                    bucket: nixCacheBucket.name,
                    lifecycle: new R2BucketLifecycle('nix-cache-lifecycle', { accountId, bucketName: nixCacheBucket.name, rules: [abortUploads(Duration.days(2))] }).id,
                    endpoint: nixCacheKeys.endpoint.origin,
                    item: vaulted('NIX_CACHE_R2', nixCacheKeys),
                    repositories: Record.fromIterableWith(
                        [forge, rasm, zirbana].filter((managedRepository) => managedRepository.name in ciRepositories),
                        ({ project: key, repository: target }) => [
                            key,
                            {
                                secrets: Record.map(ciSecrets, (value, secretName) => new github.ActionsSecret(`${key}-${secretName}`, { repository: target, secretName, value }).secretName),
                                runners: new github.ActionsVariable(`${key}-CI_RUNNERS`, { repository: target, variableName: 'CI_RUNNERS', value: runnersJson }).variableName,
                            },
                        ],
                    ),
                };
                const nxCacheBucket = new R2Bucket('nx-cache', { accountId, name: 'nx-cache' }, { protect: true });
                const nxCacheKeys = R2Credentials('nx-cache-r2', { buckets: [nxCacheBucket], access: ['Read', 'Write'], title: 'nx-cache R2' });
                const nxCacheStore = {
                    bucket: nxCacheBucket.name,
                    lifecycle: new R2BucketLifecycle('nx-cache-lifecycle', { accountId, bucketName: nxCacheBucket.name, rules: [abortUploads(Duration.days(1)), expireObjects(Duration.days(30))] }).id,
                    endpoint: nxCacheKeys.endpoint.origin,
                    item: vaulted('NX_CACHE_R2', nxCacheKeys),
                    secrets: Record.map(
                        { NX_CACHE_S3_ACCESS_KEY: nxCacheKeys.accessKeyId, NX_CACHE_S3_SECRET_KEY: nxCacheKeys.secretAccessKey },
                        (value, secretName) => new Secret(`parametric-forge-nx-cache-${secretName}`, { project: forge.doppler, config: Option.getOrThrow(Record.get(forge.branched, ciRepositories.Parametric_Forge.doppler.config)), name: secretName, value }).name,
                    ),
                };
                const runnerTemps = Record.map(
                    Record.filter(runners, (runner) => runner.repository === name),
                    ({ tempDir }, runner) => new github.ActionsVariable(`${runner}-runner-temp`, { repository, variableName: `${runner.toUpperCase()}_RUNNER_TEMP`, value: tempDir }).variableName,
                );
                const nxCacheServer = new github.ActionsVariable(`${project}-NX_SELF_HOSTED_REMOTE_CACHE_SERVER`, { repository, variableName: 'NX_SELF_HOSTED_REMOTE_CACHE_SERVER', value: nxCache }).variableName;
                const cacheBucket = new R2Bucket('rasm-ci-cache', { accountId, name: 'rasm-ci-cache' });
                const { endpoint: cacheEndpoint, accessKeyId: cacheKey, secretAccessKey: cacheSecret } = R2Credentials('rasm-ci-cache-r2', { buckets: [cacheBucket], access: ['Read', 'Write'], title: 'rasm-ci-cache R2' });
                const cache = {
                    bucket: cacheBucket.name,
                    lifecycle: new R2BucketLifecycle('rasm-ci-cache-lifecycle', {
                        accountId,
                        bucketName: cacheBucket.name,
                        rules: [abortUploads(Duration.days(1)), expireObjects(Duration.days(14))],
                    }).id,
                    secrets: {
                        zirbana: Record.map({ AWS_ACCESS_KEY_ID: cacheKey, AWS_SECRET_ACCESS_KEY: cacheSecret }, (value, secretName) => new Secret(`zirbana-ci-cache-${secretName}`, { project: zirbana.doppler, config: zirbana.held.ci, name: secretName, value }).name),
                    },
                    variables: {
                        zirbana: Record.map(
                            { RUNS_ON_S3_BUCKET_CACHE: cacheBucket.name, RUNS_ON_S3_BUCKET_ENDPOINT: cacheEndpoint.origin, RUNS_ON_S3_FORCE_PATH_STYLE: 'true', AWS_REGION: 'auto' },
                            (value, variableName) => new github.ActionsVariable(`zirbana-cargo-${variableName}`, { repository: zirbana.repository, variableName, value }).variableName,
                        ),
                    },
                };
                const owners = projects.getIamPolicyOutput({ project: cloud }, { dependsOn: apis }).policyData.apply(Schema.decodeUnknownPromise(Policy));
                const pins = getSecretsOutput({ project: forge.doppler, config: forge.held.ci }).map.apply(Schema.decodeUnknownPromise(Pins));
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
                        forge: {
                            ...forge,
                            configs: { pins: syncPins(forge.repository, forge.environments.pins.environment, 'parametric-forge') },
                            environments: Record.map(forge.environments, Struct.get('pattern')),
                        },
                        zirbana: {
                            ...zirbana,
                            configs: {
                                ci: sync('zirbana-ci', { ...synced, project: zirbana.doppler, repoName: zirbana.repository, config: zirbana.held.ci }),
                                pins: syncPins(zirbana.repository, zirbana.environments.pins.environment, 'zirbana'),
                            },
                            environments: Record.map(zirbana.environments, Struct.get('pattern')),
                        },
                    },
                    configs: {
                        ci: sync(`${project}-ci`, { ...synced, config: held.ci }),
                        release: sync(`${project}-release`, { ...synced, config: held.release, environmentName: environments.release.environment }),
                        dispatch: new Webhook(`${project}-deploy`, { project: doppler, url: interpolate`https://api.github.com/repos/${fullName}/dispatches`, authentication: { type: 'Bearer', token: secret(token) }, payload: '{"event_type":"deploy"}', enabledConfigs: [held.deploy] }).slug,
                    },
                    environments: Record.map(environments, Struct.get('pattern')),
                    feed: new R2CustomDomain(feed.domain, { accountId, bucketName: bucket.name, domain: feed.domain, enabled: true, zoneId: feed.zone === domain ? zoneId : getZoneOutput({ filter: { name: feed.zone } }).zoneId }).domain,
                    feedSecrets,
                    fleet,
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
                    magicDns: new DnsPreferences('tailnet', { magicDns: true }).magicDns,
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
