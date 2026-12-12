import { workspaceRoot } from '@nx/devkit';
import { DnsRecord, getZeroTrustOrganizationOutput, getZoneOutput, R2Bucket, R2BucketLifecycle, R2CustomDomain, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization } from '@pulumi/cloudflare';
import { iam, projects, serviceaccount } from '@pulumi/gcp';
import github from '@pulumi/github';
import { type Input, interpolate, type Output, jsonStringify, secret } from '@pulumi/pulumi';
import { Acl, DnsPreferences, TailnetSettings } from '@pulumi/tailscale';
import { BranchConfig, Environment, getSecretsOutput, Project, Secret, secretssync, Webhook } from '@pulumiverse/doppler';
import { R2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Array, Data, Duration, Effect, FileSystem, Path, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const baseSettings = {
    hasIssues: true,
    allowMergeCommit: false,
    allowUpdateBranch: true,
    deleteBranchOnMerge: true,
    squashMergeCommitTitle: 'PR_TITLE',
    squashMergeCommitMessage: 'PR_BODY',
} as const;
const identities = {
    release: { accountId: 'chrome-web-store', displayName: 'Chrome Web Store publishing', roles: [], variables: { CHROME_WEB_STORE_PUBLISHER: 'ead12e33-919c-497e-b162-59d21db1294a' } },
    deploy: { accountId: 'deploy', displayName: 'Stack deploys', roles: ['roles/browser', 'roles/serviceusage.serviceUsageAdmin', 'roles/iam.workloadIdentityPoolAdmin', 'roles/iam.serviceAccountAdmin'], variables: {} },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, description: Schema.NonEmptyString, repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+https://github.com/', Schema.NonEmptyString, '/', Schema.NonEmptyString, '.git']) }) }));
const Feed = Schema.TemplateLiteralParser(['SPARKLE_FEED_URL = ', Schema.URLFromString]);
const Policy = Schema.fromJsonString(Schema.Struct({ bindings: Schema.Struct({ role: Schema.String, members: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) }));
const Pins = Schema.Struct({ PINS_APP_CLIENT_ID: Schema.NonEmptyString, PINS_APP_PRIVATE_KEY: Schema.NonEmptyString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const managed = <E extends string, D extends string>(
    name: string,
    {
        description,
        project,
        secrets = description,
        visibility = 'public',
        configs,
        branches = {},
        deployments,
    }: {
        readonly description: string;
        readonly project: string;
        readonly secrets?: string;
        readonly visibility?: 'public' | 'private';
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
            visibility,
            ...baseSettings,
            ...(visibility === 'public' ? { securityAndAnalysis: { secretScanning: { status: 'disabled' }, secretScanningPushProtection: { status: 'disabled' } } } : {}),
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
    const branched = Record.map(branches, (environment, branch) => new BranchConfig(`${project}-${branch}`, { project: doppler, environment: held[environment], name: branch }, { protect: true }).name);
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
    return { repository, fullName, repoId, alerts, workflowPermissions, doppler, held, branched, environments };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

class Repository extends Data.Class<{
    readonly project: string;
    readonly description: string;
    readonly owner: string;
    readonly name: string;
    readonly feed: { readonly domain: string; readonly zone: string };
}> {
    // --- [IDENTITY]

    static readonly configs = ['dev', 'ci', 'release', 'deploy'] as const;
    static readonly secrets = ['CLOUDFLARE_ACCOUNT_ID', 'GITHUB_TOKEN'] as const;
    static readonly read = Effect.gen(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const manifest = yield* Effect.flatMap(fs.readFileString(path.join(workspaceRoot, 'package.json')), Schema.decodeEffect(Manifest));
        const xcconfig = yield* fs.readFileString(path.join(workspaceRoot, '.config/xcode/sparkle.xcconfig'));
        const [, { hostname }] = yield* Effect.fromOption(Array.findFirst(xcconfig.split('\n'), (line) => Schema.decodeUnknownOption(Feed)(line.replace('/$()/', '//'))));
        const [, owner, , name] = manifest.repository.url;
        return new Repository({ project: manifest.name, description: manifest.description, owner, name, feed: { domain: hostname, zone: hostname.split('.').slice(1).join('.') } });
    });

    // --- [STACK]

    stack({ CLOUDFLARE_ACCOUNT_ID: accountId, GITHUB_TOKEN: token }: Readonly<Record<(typeof Repository.secrets)[number], string>>) {
        const { name, project, description, feed } = this;
        return Path.Path.useSync((path) => {
            const cloud = [project, 'release' satisfies (typeof Repository.configs)[number]].join('-');
            const organization = getZeroTrustOrganizationOutput({ accountId });
            const { repository, fullName, repoId, alerts, workflowPermissions, doppler, held, environments } = managed(name, {
                description,
                project,
                configs: Repository.configs,
                deployments: {
                    release: { branchPattern: 'main' },
                    deploy: { branchPattern: 'main' },
                    pins: { branchPattern: 'main' },
                },
            });
            const synced = { integration: '51df65fc-7097-4d4d-a4ca-308ce2a5918a', project: doppler, syncTarget: 'repo', repoName: repository, deleteBehavior: 'delete_from_target' };
            const bucket = new R2Bucket(`${name}-updates`, { accountId, name: `${name.toLowerCase()}-updates` }, { protect: true });
            const { endpoint, accessKeyId, secretAccessKey } = R2Credentials(`${name}-updates-r2`, { buckets: [bucket], access: ['Read', 'Write'], title: `${name} updates R2` });
            const feedSecrets = Record.map({ RCLONE_S3_ACCESS_KEY_ID: accessKeyId, RCLONE_S3_SECRET_ACCESS_KEY: secretAccessKey }, (value, secretName) => new Secret(`${name}-updates-${secretName}`, { project: doppler, config: held.release, name: secretName, value }).name);
            const serverTags = ['tag:server'] as const;
            const policy = {
                tagOwners: Record.fromIterableWith(serverTags, (tag) => [tag, ['autogroup:admin']]),
                grants: [
                    { src: ['autogroup:member'], dst: ['*'], ip: ['*'] },
                    { src: [...serverTags], dst: [...serverTags], ip: ['tcp:443', 'udp:443'] },
                    { src: ['autogroup:member', ...serverTags], dst: [...serverTags], app: { 'tailscale.com/cap/relay': [] } },
                ],
                ssh: [{ action: 'accept', src: ['autogroup:member'], dst: [...serverTags], users: ['autogroup:nonroot', 'root'] }],
                nodeAttrs: [{ target: ['autogroup:member'], attr: ['funnel'] }],
            };
            const tailnet = new Acl('tailnet', { acl: interpolate`${jsonStringify(policy, undefined, '\t')}\n`, overwriteExistingContent: true });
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
                project: 'parametric-forge',
                secrets: 'macOS machine and Home Manager toolchain secrets',
                configs: ['dev', 'ci'],
                branches: { dev_machine: 'dev' },
                deployments: { pins: { branchPattern: 'main' } },
            });
            const zirbana = managed('zirbana', {
                description: 'Declare whole backends: machines, networking, parts, apps, daemons, workers',
                project: 'zirbana',
                secrets: 'Zirbana development and CI secrets',
                visibility: 'public',
                configs: ['dev', 'ci'],
                deployments: {
                    pins: { branchPattern: 'main' },
                    registry: { branchPattern: 'main' },
                    release: { tagPattern: 'v*' },
                },
            });
            const fleetZone = getZoneOutput({ filter: { name: 'parametric-arsenal.cloud' } }).zoneId;
            const fleet = Record.map(
                {
                    'lucky.parametric-arsenal.cloud': {
                        address: '31.97.131.41',
                        cnames: ['atuin.parametric-arsenal.cloud', 'nix-cache.parametric-arsenal.cloud'],
                    },
                    'derby.parametric-arsenal.cloud': {
                        address: '45.90.223.193',
                        cnames: ['nx-cache.parametric-arsenal.cloud', 'storage.parametric-arsenal.cloud'],
                    },
                },
                ({ address, cnames }, host) => {
                    const target = new DnsRecord(host, { zoneId: fleetZone, name: host, type: 'A', content: address, ttl: 1, proxied: false }).name;
                    return {
                        host: target,
                        cnames: cnames.map((cname) => new DnsRecord(cname, { zoneId: fleetZone, name: cname, type: 'CNAME', content: target, ttl: 1, proxied: false }).name),
                    };
                },
            );
            const nixCacheBucket = new R2Bucket('nix-cache', { accountId, name: 'nix-cache' }, { protect: true });
            const nixCache = {
                bucket: nixCacheBucket.name,
                lifecycle: new R2BucketLifecycle('nix-cache-lifecycle', {
                    accountId,
                    bucketName: nixCacheBucket.name,
                    rules: [
                        {
                            id: 'abort-incomplete-multipart-uploads',
                            enabled: true,
                            conditions: { prefix: '' },
                            abortMultipartUploadsTransition: { condition: { type: 'Age', maxAge: Duration.toSeconds(Duration.days(2)) } },
                        },
                    ],
                }).id,
                endpoint: R2Credentials('nix-cache-r2', { buckets: [nixCacheBucket], access: ['Read', 'Write'], title: 'nix-cache R2' }).endpoint.origin,
                variables: Record.map(
                    { 'parametric-forge': forge.repository, rasm: repository, zirbana: zirbana.repository },
                    (repo, key) =>
                        new github.ActionsVariable(`${key}-NIKS3_SERVER_URL`, {
                            repository: repo,
                            variableName: 'NIKS3_SERVER_URL',
                            value: 'https://nix-cache.parametric-arsenal.cloud',
                        }).variableName,
                ),
            };
            const ciCacheBucket = new R2Bucket('rasm-ci-cache', { accountId, name: 'rasm-ci-cache' });
            const ciCacheCreds = R2Credentials('rasm-ci-cache-r2', { buckets: [ciCacheBucket], access: ['Read', 'Write'], title: 'rasm-ci-cache R2' });
            const ciCacheSecretValues = { AWS_ACCESS_KEY_ID: ciCacheCreds.accessKeyId, AWS_SECRET_ACCESS_KEY: ciCacheCreds.secretAccessKey } as const;
            const ciCacheVars = {
                RUNS_ON_S3_BUCKET_CACHE: ciCacheBucket.name,
                RUNS_ON_S3_BUCKET_ENDPOINT: ciCacheCreds.endpoint.origin,
                RUNS_ON_S3_FORCE_PATH_STYLE: 'true',
                AWS_REGION: 'auto',
            } as const;
            const ciCache = {
                bucket: ciCacheBucket.name,
                lifecycle: new R2BucketLifecycle('rasm-ci-cache-lifecycle', {
                    accountId,
                    bucketName: ciCacheBucket.name,
                    rules: [
                        {
                            id: 'abort-incomplete-multipart-uploads',
                            enabled: true,
                            conditions: { prefix: '' },
                            abortMultipartUploadsTransition: { condition: { type: 'Age', maxAge: Duration.toSeconds(Duration.days(1)) } },
                        },
                        {
                            id: 'expire-14d',
                            enabled: true,
                            conditions: { prefix: '' },
                            deleteObjectsTransition: { condition: { type: 'Age', maxAge: Duration.toSeconds(Duration.days(14)) } },
                        },
                    ],
                }).id,
                secrets: {
                    rasm: Record.map(ciCacheSecretValues, (value, secretName) => new Secret(`rasm-ci-cache-${secretName}`, { project: doppler, config: held.ci, name: secretName, value }).name),
                    zirbana: Record.map(ciCacheSecretValues, (value, secretName) => new Secret(`zirbana-ci-cache-${secretName}`, { project: zirbana.doppler, config: zirbana.held.ci, name: secretName, value }).name),
                },
                variables: {
                    rasm: Record.map(ciCacheVars, (value, variableName) => new github.ActionsVariable(`cargo-${variableName}`, { repository, variableName, value }).variableName),
                    zirbana: Record.map(ciCacheVars, (value, variableName) => new github.ActionsVariable(`zirbana-cargo-${variableName}`, { repository: zirbana.repository, variableName, value }).variableName),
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
                            ci: new secretssync.GithubActions('zirbana-ci', { ...synced, project: zirbana.doppler, repoName: zirbana.repository, config: zirbana.held.ci }).config,
                            pins: syncPins(zirbana.repository, zirbana.environments.pins.environment, 'zirbana'),
                        },
                        environments: Record.map(zirbana.environments, Struct.get('pattern')),
                    },
                },
                configs: {
                    ci: new secretssync.GithubActions(`${project}-ci`, { ...synced, config: held.ci }).config,
                    pins: syncPins(repository, environments.pins.environment, project),
                    release: new secretssync.GithubActions(`${project}-release`, { ...synced, config: held.release, environmentName: environments.release.environment }).config,
                    dispatch: new Webhook(`${project}-deploy`, { project: doppler, url: interpolate`https://api.github.com/repos/${fullName}/dispatches`, authentication: { type: 'Bearer', token: secret(token) }, payload: '{"event_type":"deploy"}', enabledConfigs: [held.deploy] }).slug,
                },
                environments: Record.map(environments, Struct.get('pattern')),
                feed: new R2CustomDomain(feed.domain, { accountId, bucketName: bucket.name, domain: feed.domain, enabled: true, zoneId: getZoneOutput({ filter: { name: feed.zone } }).zoneId }).domain,
                feedSecrets,
                fleet,
                nixCache,
                ciCache,
                alerts,
                workflowPermissions,
                tailnet: tailnet.id,
                updates: new TailnetSettings('tailnet', { devicesAutoUpdatesOn: true, httpsEnabled: true, usersApprovalOn: false, aclsExternallyManagedOn: true, aclsExternalLink: interpolate`https://github.com/${fullName}/blob/HEAD/${path.relative(workspaceRoot, import.meta.filename)}` }).devicesAutoUpdatesOn,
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
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Repository };
