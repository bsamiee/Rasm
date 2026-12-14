import { join } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { getZeroTrustOrganizationOutput, R2Bucket, R2CustomDomain, Ruleset, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization } from '@pulumi/cloudflare';
import type { SecretsSyncGithubActionsArgs } from '@pulumi/doppler';
import github from '@pulumi/github';
import { getVaultOutput, Item, type ItemArgs } from '@pulumi/onepassword';
import { type Input, interpolate, jsonStringify, secret } from '@pulumi/pulumi';
import { R2BucketRules } from '@rasm/web-hosting/deploy/r2-bucket-rules.node';
import { R2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Array, Cause, Config, Duration, Effect, FileSystem, Option, Record, Schema, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { Federation } from '#/federation';
import { Fleet } from '#/fleet';
import { Hosting } from '#/hosting';
import { Tailnet } from '#/tailnet';
import { Zone } from '#/zone';

// --- [CONSTANTS] -----------------------------------------------------------------------

const merging = { allowMergeCommit: false, deleteBranchOnMerge: true } as const;
const caches = {
    nixCache: { protect: true, abortMultipartUpload: Duration.days(2) },
    nxCache: { protect: true, abortMultipartUpload: Duration.days(1), expire: { '': Duration.days(30) } },
    ciCache: { protect: false, abortMultipartUpload: Duration.days(1), expire: { '': Duration.days(14) } },
};

// --- [MODELS] --------------------------------------------------------------------------

const Secrets = Schema.Struct(Struct.Record(['DOPPLER_IAC_TOKEN', 'GITHUB_TOKEN', 'NIX_CACHE_SIGNING_KEY'], Schema.NonEmptyString)).pipe(Config.schema);
const Pins = Schema.Struct(Struct.Record(['PINS_APP_CLIENT_ID', 'PINS_APP_PRIVATE_KEY'], Schema.NonEmptyString));
const decodePins = Schema.decodeUnknownPromise(Pins);
const readIntegrations = HttpClientResponse.schemaBodyJson(Schema.Struct({ integrations: Schema.Array(Schema.Struct({ slug: Schema.NonEmptyString, name: Schema.String, type: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const need = <A>(found: Option.Option<A>, subject: string) => Effect.fromOption(found, () => new Cause.NoSuchElementError(`${subject} is missing`));
const setVariables = (prefix: string, repository: Input<string>, rows: Record.ReadonlyRecord<string, Input<string>>, aliasPrefix?: string) =>
    Record.map(rows, (value, variableName) => new github.ActionsVariable(`${prefix}-${variableName}`, { repository, variableName, value }, aliasPrefix === undefined ? undefined : { aliases: [{ name: `${aliasPrefix}-${variableName}` }] }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Repository = Effect.fnUntraced(function* ({ description, account, name, cloud }: Readonly<Record<'description' | 'account' | 'name' | 'cloud', string>>) {
    const fleet = yield* Fleet.read;
    const {
        cloudflare: { accountId, buckets },
        secrets,
    } = fleet;
    const { DOPPLER_IAC_TOKEN, GITHUB_TOKEN, NIX_CACHE_SIGNING_KEY } = yield* Secrets;
    const integration = yield* HttpClientRequest.get('https://api.doppler.com/v3/integrations').pipe(
        HttpClientRequest.bearerToken(DOPPLER_IAC_TOKEN),
        HttpClient.execute,
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap(readIntegrations),
        Effect.provide(FetchHttpClient.layer),
        Effect.flatMap(({ integrations }) =>
            need(
                Array.findFirst(integrations, (entry) => entry.type === 'github-actions' && entry.name === account),
                `Doppler GitHub integration of ${account}`,
            ),
        ),
    );
    const xcconfig = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, '.config/xcode/app.xcconfig')));
    const feed = yield* need(Option.fromNullishOr(/^SPARKLE_FEED_URL = https:\/\$\(\)\/(?<host>[^/]+)/mu.exec(xcconfig)?.groups?.['host']), 'SPARKLE_FEED_URL of app.xcconfig');
    const platform = yield* need(Record.get(fleet.repositories, fleet.platform), `Repository row of ${fleet.platform}`);
    const { zoneId, acme } = Zone(fleet);
    const { events } = yield* Tailnet({ serverTags: fleet.serverTags, repository: `${account}/${name}`, receiver: yield* Hosting.receiver(secrets.TAILSCALE_WEBHOOK_SECRET.item, fleet.domain) });

    // --- [CACHES]

    const stores = Record.map(caches, ({ protect, ...rules }, role) => {
        const bucket = new R2Bucket(buckets[role], { accountId, name: buckets[role], forceDestroy: !protect }, { protect });
        R2BucketRules(`${buckets[role]}-lifecycle`, bucket, rules);
        return { bucket, ...R2Credentials(`${buckets[role]}-r2`, { buckets: [bucket], access: ['Read', 'Write'], title: `${buckets[role]} R2` }) };
    });
    const ciCacheRead = R2Credentials(`${buckets.ciCache}-read-r2`, { buckets: [stores.ciCache.bucket], access: ['Read'], title: `${buckets.ciCache} Read R2` });
    const nixCacheHost = `nix-cache.${fleet.domain}`;
    const nixCacheDomain = new R2CustomDomain(nixCacheHost, { accountId, bucketName: stores.nixCache.bucket.name, domain: nixCacheHost, enabled: true, minTls: '1.2', zoneId });
    const nixCacheRules = new Ruleset('nix-cache-rules', {
        zoneId,
        name: 'Nix cache edge rules',
        kind: 'zone',
        phase: 'http_request_cache_settings',
        rules: [
            {
                ref: 'nix_cache_nar',
                description: 'Cache immutable Nix NAR archives for 30 days without caching 404 responses',
                enabled: true,
                expression: `(http.host eq "${nixCacheHost}" and starts_with(http.request.uri.path, "/nar/"))`,
                action: 'set_cache_settings',
                actionParameters: {
                    cache: true,
                    edgeTtl: {
                        mode: 'override_origin',
                        default: Duration.toSeconds(Duration.days(30)),
                        statusCodeTtls: [{ statusCode: 404, value: -1 }],
                    },
                },
            },
            {
                ref: 'nix_cache_metadata',
                description: 'Cache 200 Nix narinfo and cache info for 300s without caching 404 responses',
                enabled: true,
                expression: `(http.host eq "${nixCacheHost}" and (ends_with(http.request.uri.path, ".narinfo") or http.request.uri.path eq "/nix-cache-info"))`,
                action: 'set_cache_settings',
                actionParameters: {
                    cache: true,
                    edgeTtl: {
                        mode: 'bypass_by_default',
                        statusCodeTtls: [{ statusCode: 200, value: Duration.toSeconds(Duration.minutes(5)) }],
                    },
                },
            },
        ],
    });

    // --- [REPOSITORIES]

    const provider = yield* Effect.promise(() => import('@pulumi/doppler'));
    const pins = provider.getSecretsOutput({ project: platform.doppler.project, config: 'ci' }).map.apply(decodePins);
    const openConfig = (project: string, doppler: Input<string>, slug: string) => new provider.Environment(`${project}-${slug}`, { project: doppler, slug, name: slug }, { protect: true }).slug;
    const sync = (key: string, args: Pick<SecretsSyncGithubActionsArgs, 'project' | 'config' | 'repoName' | 'environmentName'>) =>
        new provider.SecretsSyncGithubActions(key, { integration: integration.slug, syncTarget: 'repo', deleteBehavior: 'delete_from_target', ...args }, { aliases: [{ type: 'doppler:secretsSync/githubActions:GithubActions' }] });
    const managed = Record.map(fleet.repositories, ({ doppler: { project, config }, environments, ciCache }, key) => {
        const isHome = key === name;
        const options = { protect: true, ignoreChanges: isHome ? [] : ['description'] };
        const stated = isHome ? { description } : {};
        const {
            name: repository,
            fullName,
            repoId,
        } = new github.Repository(
            key,
            {
                name: key,
                ...stated,
                visibility: 'public',
                hasIssues: true,
                allowUpdateBranch: true,
                squashMergeCommitTitle: 'PR_TITLE',
                squashMergeCommitMessage: 'PR_BODY',
                ...merging,
                securityAndAnalysis: { secretScanning: { status: 'disabled' }, secretScanningPushProtection: { status: 'disabled' } },
            },
            options,
        );
        const doppler = new provider.Project(project, { name: project, ...stated }, options).name;
        const configs = { dev: openConfig(project, doppler, 'dev'), ci: openConfig(project, doppler, 'ci') };
        const createEnvironment = (environment: string, policy: { readonly branchPattern: string } | { readonly tagPattern: string }) => {
            const { environment: created } = new github.RepositoryEnvironment(`${key}-${environment}`, { repository, environment, deploymentBranchPolicy: { protectedBranches: false, customBranchPolicies: true } });
            return new github.RepositoryEnvironmentDeploymentPolicy(`${key}-${environment}-${'tagPattern' in policy ? 'tag' : policy.branchPattern}`, { repository, environment: created, ...policy }).environment;
        };
        const cacheEnvironment = createEnvironment('cache', { branchPattern: 'main' });
        const deployed = { cache: cacheEnvironment, ...Record.map(environments, (policy, environment) => createEnvironment(environment, policy)) };
        return {
            repository,
            fullName,
            repoId,
            doppler,
            project,
            environments: deployed,
            ci: key === fleet.platform ? [] : [sync(`${project}-ci`, { project: doppler, config: configs.ci, repoName: repository })],
            branches: Record.map(
                Record.filter(configs, (_, slug) => config.startsWith(`${slug}_`)),
                (environment) => new provider.Config(`${project}-${config}`, { project: doppler, environment, name: config }, { protect: true, aliases: [{ type: 'doppler:index/branchConfig:BranchConfig' }] }),
            ),
            secrets: [
                ['cache', cacheEnvironment] as const,
                ...Record.get(deployed, 'registry').pipe(
                    Option.map((environment) => ['registry', environment] as const),
                    Option.toArray,
                ),
            ].flatMap(([envName, environment]) =>
                Record.collect(
                    { NIX_CACHE_R2_ACCESS_KEY: stores.nixCache.accessKeyId, NIX_CACHE_R2_SECRET_KEY: stores.nixCache.secretAccessKey, NIX_CACHE_SIGNING_KEY: secret(NIX_CACHE_SIGNING_KEY) },
                    (secretName, value) => new github.ActionsEnvironmentSecret(`${project}-${envName}-${secretName}`, { repository, environment, secretName, value }),
                ),
            ),
            pins: Record.get(deployed, 'pins').pipe(Option.map((environment) => Record.map(Pins.fields, (_, secretName) => new github.ActionsEnvironmentSecret(`${project}-pins-${secretName}`, { repository, environment, secretName, value: secret(pins.apply(Struct.get(secretName))) })))),
            variables: setVariables(project, repository, {
                CI_RUNNERS: jsonStringify(fleet.ciRunners),
                ...Record.mapEntries(
                    Record.filter(fleet.runners, (runner) => runner.repository === key),
                    ({ tempDir }, runner) => [`${runner.toUpperCase()}_RUNNER_TEMP`, tempDir],
                ),
                ...(isHome && { NX_SELF_HOSTED_REMOTE_CACHE_SERVER: fleet.nxCache }),
            }),
            alerts: new github.RepositoryVulnerabilityAlerts(`${key}-vulnerability-alerts`, { repository, enabled: false }),
            permissions: new github.WorkflowRepositoryPermissions(`${key}-workflow-permissions`, { repository, defaultWorkflowPermissions: 'read', canApprovePullRequestReviews: true }),
            ciCache: ciCache
                ? {
                      readSecrets: Record.map({ AWS_ACCESS_KEY_ID: ciCacheRead.accessKeyId, AWS_SECRET_ACCESS_KEY: ciCacheRead.secretAccessKey }, (value, secretName) => new provider.Secret(`${project}-ci-cache-${secretName}`, { project: doppler, config: configs.ci, name: secretName, value })),
                      writeSecrets: Record.map({ AWS_ACCESS_KEY_ID: stores.ciCache.accessKeyId, AWS_SECRET_ACCESS_KEY: stores.ciCache.secretAccessKey }, (value, secretName) => new github.ActionsEnvironmentSecret(`${project}-cache-${secretName}`, { repository, environment: cacheEnvironment, secretName, value })),
                      variables: setVariables(
                          `${key}-ci-cache`,
                          repository,
                          { RUNS_ON_S3_BUCKET_CACHE: buckets.ciCache, RUNS_ON_S3_BUCKET_ENDPOINT: stores.ciCache.endpoint.origin, RUNS_ON_S3_FORCE_PATH_STYLE: 'true', AWS_REGION: 'auto' },
                          `${key}-cargo`,
                      ),
                  }
                : {},
        };
    });
    const home = yield* need(Record.get(managed, name), `Repository row of ${name}`);
    const release = yield* need(Record.get(home.environments, 'release'), `Release environment of ${name}`);
    const deploy = yield* need(Record.get(home.environments, 'deploy'), `Deploy environment of ${name}`);
    const configs = { release: openConfig(home.project, home.doppler, 'release'), deploy: openConfig(home.project, home.doppler, 'deploy') };

    // --- [ACCOUNTS]

    const updates = new R2Bucket(`${name}-updates`, { accountId, name: `${name.toLowerCase()}-updates` }, { protect: true });
    R2BucketRules(`${name}-updates-lifecycle`, updates, { abortMultipartUpload: Duration.days(2) });
    const published = R2Credentials(`${name}-updates-r2`, { buckets: [updates], access: ['Read', 'Write'], title: `${name} updates R2` });
    const federation = Federation(cloud, {
        name,
        repoId: home.repoId,
        repository: home.repository,
        environments: {
            release: { environment: release, variables: { CHROME_WEB_STORE_PUBLISHER: fleet.chromeWebStore.publisherId, SPARKLE_FEED_BUCKET: updates.name, RCLONE_S3_ENDPOINT: published.endpoint.origin } },
            deploy: { environment: deploy, variables: {} },
        },
    });
    const organization = getZeroTrustOrganizationOutput({ accountId });
    const vault = getVaultOutput({ name: fleet.tokenVault }).uuid;
    const login = ({ accessKeyId, secretAccessKey, endpoint }: Pick<ReturnType<typeof R2Credentials>, 'accessKeyId' | 'secretAccessKey' | 'endpoint'>) => ({ category: 'login', username: accessKeyId, password: secretAccessKey, url: endpoint.origin });
    const items: Readonly<Record<keyof Fleet['secrets'], Omit<ItemArgs, 'vault' | 'title'>>> = {
        NIX_CACHE_R2_ACCESS_KEY: login(stores.nixCache),
        NX_CACHE_S3_ACCESS_KEY: login(stores.nxCache),
        CLOUDFLARE_DNS_TOKEN: { category: 'password', password: acme.value },
        TAILSCALE_WEBHOOK_SECRET: { category: 'password', password: events.secret },
    };
    return {
        repository: home.fullName,
        nixCache: nixCacheDomain.domain,
        nixCacheRules: nixCacheRules.id,
        assets: new github.Repository(`${name}-Assets`, { name: `${name}-Assets`, description: `Binary assets ${name} holds as a private submodule`, visibility: 'private', ...merging }, { protect: true }).fullName,
        items: Record.collect(items, (row, args) => new Item(secrets[row].item, { vault, title: secrets[row].item, ...args }).title),
        access: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true, aliases: [{ name: organization.name }] }).authDomain,
        identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true, aliases: [{ name: interpolate`${organization.name}-onetimepin` }] }).id,
        federation: federation.impersonation.members,
        release: {
            sync: sync(`${home.project}-release`, { project: home.doppler, config: configs.release, repoName: home.repository, environmentName: release }).config,
            secrets: Record.collect({ RCLONE_S3_ACCESS_KEY_ID: published.accessKeyId, RCLONE_S3_SECRET_ACCESS_KEY: published.secretAccessKey }, (secretName, value) => new provider.Secret(`${name}-updates-${secretName}`, { project: home.doppler, config: configs.release, name: secretName, value }).name),
            feed: new R2CustomDomain(feed, { accountId, bucketName: updates.name, domain: feed, enabled: true, zoneId }).domain,
        },
        deploy: {
            receiver: new provider.Secret(`${home.project}-deploy-${secrets.TAILSCALE_WEBHOOK_SECRET.item}`, { project: home.doppler, config: configs.deploy, name: secrets.TAILSCALE_WEBHOOK_SECRET.item, value: events.secret }).name,
            reader: new github.ActionsEnvironmentSecret(`${name}-deploy-DOPPLER_TOKEN`, {
                repository: home.repository,
                environment: deploy,
                secretName: 'DOPPLER_TOKEN',
                value: new provider.ServiceToken(`${home.project}-deploy-github`, { project: home.doppler, config: configs.deploy, name: 'github-actions', access: 'read' }).key,
            }).secretName,
            dispatch: new provider.Webhook(`${home.project}-deploy`, {
                project: home.doppler,
                url: interpolate`https://api.github.com/repos/${home.fullName}/dispatches`,
                authentication: { type: 'Bearer', token: secret(GITHUB_TOKEN) },
                payload: '{"event_type":"deploy"}',
                enabledConfigs: [configs.deploy],
            }).slug,
        },
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Repository };
