import { join } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { getZoneOutput, R2Bucket, R2CustomDomain } from '@pulumi/cloudflare';
import { Config, Environment, getSecretsOutput, Project, Secret, SecretsSyncGithubActions, type SecretsSyncGithubActionsArgs, ServiceToken, Webhook } from '@pulumi/doppler';
import github from '@pulumi/github';
import { getOrganization, getProject, type Input, interpolate, StackReference, secret } from '@pulumi/pulumi';
import { R2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Array, Data, Duration, Effect, FileSystem, Option, Record, Schema, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { InfraError } from '#/errors';
import { Federation } from '#/federation';
import { Fleet } from '#/fleet';
import { Hosting } from '#/hosting';
import { Store } from '#/store';
import { Tailnet } from '#/tailnet';
import { Vault } from '#/vault';
import { Workspace } from '#/workspace';
import { Zone } from '#/zone';

// --- [CONSTANTS] -----------------------------------------------------------------------

const settings = {
    hasIssues: true,
    allowMergeCommit: false,
    allowUpdateBranch: true,
    deleteBranchOnMerge: true,
    squashMergeCommitTitle: 'PR_TITLE',
    squashMergeCommitMessage: 'PR_BODY',
} as const;
const caches = {
    nixCache: { protect: true, abortMultipartUpload: Duration.days(2), expire: {}, cors: [] },
    nxCache: { protect: true, abortMultipartUpload: Duration.days(1), expire: { '': Duration.days(30) }, cors: [] },
    ciCache: { protect: false, abortMultipartUpload: Duration.days(1), expire: { '': Duration.days(14) }, cors: [] },
} satisfies Record<keyof Fleet['cloudflare']['buckets'], Parameters<typeof Store>[1]['buckets'][number][1]>;

// --- [MODELS] --------------------------------------------------------------------------

const Feed = Schema.TemplateLiteralParser(['SPARKLE_FEED_URL = ', Schema.URLFromString]);
const Pins = Schema.Struct(Struct.Record(['PINS_APP_CLIENT_ID', 'PINS_APP_PRIVATE_KEY'], Schema.NonEmptyString));
const Integrations = Schema.Struct({ integrations: Schema.Array(Schema.Struct({ slug: Schema.NonEmptyString, name: Schema.String, type: Schema.String })) });
const readFeed = Schema.decodeUnknownOption(Feed);
const readPins = Schema.decodeUnknownPromise(Pins);
const readIntegrations = HttpClientResponse.schemaBodyJson(Integrations);
const encodeRunners = Schema.encodeEffect(Schema.fromJsonString(Fleet.fields.ciRunners));

// --- [OPERATIONS] ----------------------------------------------------------------------

const findIntegration = (account: string, token: string) =>
    HttpClientRequest.get('https://api.doppler.com/v3/integrations').pipe(
        HttpClientRequest.bearerToken(token),
        HttpClient.execute,
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap(readIntegrations),
        Effect.provide(FetchHttpClient.layer),
        Effect.flatMap(({ integrations }) =>
            Effect.fromOption(
                Array.findFirst(integrations, ({ name, type }) => type === 'github-actions' && name === account),
                () => InfraError.of({ _tag: 'Missing' }, `Doppler GitHub integration of ${account}`),
            ),
        ),
        Effect.map(Struct.get('slug')),
    );
const select = <A>(rows: Record.ReadonlyRecord<string, A>, key: string, subject: string) => Effect.fromOption(Record.get(rows, key), () => InfraError.of({ _tag: 'Missing' }, `${key} ${subject}`));
const openConfigs = <const E extends string>(project: string, doppler: Input<string>, slugs: readonly E[]) => Record.map(Struct.Record(slugs, undefined), (_, slug) => new Environment(`${project}-${slug}`, { project: doppler, slug, name: slug }, { protect: true }).slug);
const manage = Effect.fnUntraced(function* (name: string, { doppler: scope, environments, ciCache }: Fleet['repositories'][string], description?: string) {
    const { project, config } = yield* Effect.fromOption(Option.fromNullishOr(scope), () => InfraError.of({ _tag: 'Missing' }, `${name} Doppler scope`));
    const options = { protect: true, ignoreChanges: description === undefined ? ['description'] : [] };
    const { name: repository, fullName, repoId } = new github.Repository(name, { name, description, visibility: 'public', ...settings, securityAndAnalysis: { secretScanning: { status: 'disabled' }, secretScanningPushProtection: { status: 'disabled' } } }, options);
    const doppler = new Project(project, { name: project, description }, options).name;
    const configs = openConfigs(project, doppler, ['dev', 'ci']);
    return {
        project,
        repository,
        fullName,
        repoId,
        doppler,
        configs,
        ciCache,
        branches: Struct.keys(configs)
            .filter((environment) => config.startsWith(`${environment}_`))
            .map((environment) => new Config(`${project}-${config}`, { project: doppler, environment: configs[environment], name: config }, { protect: true, aliases: [{ type: 'doppler:index/branchConfig:BranchConfig' }] }).name),
        environments: Record.map(environments, (policy, environment) => {
            const { environment: created } = new github.RepositoryEnvironment(`${name}-${environment}`, { repository, environment, deploymentBranchPolicy: { protectedBranches: false, customBranchPolicies: true } });
            return new github.RepositoryEnvironmentDeploymentPolicy(`${name}-${environment}-${'tagPattern' in policy ? 'tag' : policy.branchPattern}`, { repository, environment: created, ...policy }).environment;
        }),
        alerts: new github.RepositoryVulnerabilityAlerts(`${name}-vulnerability-alerts`, { repository, enabled: false }).enabled,
        permissions: new github.WorkflowRepositoryPermissions(`${name}-workflow-permissions`, { repository, defaultWorkflowPermissions: 'read', canApprovePullRequestReviews: true }).defaultWorkflowPermissions,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class Repository extends Data.Class<{ readonly workspace: Workspace; readonly feed: string; readonly receiver: Hosting; readonly fleet: Fleet }> {
    // --- [IDENTITY]

    static readonly secrets = ['DOPPLER_IAC_TOKEN', 'GITHUB_TOKEN', 'NIX_CACHE_SIGNING_KEY', 'OP_SERVICE_ACCOUNT_TOKEN'] as const;
    static readonly read = Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const sparkle = '.config/xcode/app.xcconfig';
        const [workspace, xcconfig, fleet] = yield* Effect.all([Workspace.read, fs.readFileString(join(workspaceRoot, sparkle)), Fleet.read], { concurrency: 'unbounded' });
        const [, { hostname: feed }] = yield* Effect.fromOption(
            Array.findFirst(xcconfig.split(/\r?\n/u), (line) => readFeed(line.replace('/$()/', '//'))),
            () => InfraError.of({ _tag: 'Missing' }, `${sparkle}: SPARKLE_FEED_URL`),
        );
        return new Repository({ workspace, feed, receiver: yield* Hosting.binding(fleet.secrets.TAILSCALE_WEBHOOK_SECRET.item), fleet });
    });

    // --- [STACK]

    stack(rows: Readonly<Record<(typeof Repository.secrets)[number], string>>) {
        const { workspace, feed, receiver, fleet } = this;
        const {
            cloudflare: { accountId, buckets },
            secrets,
        } = fleet;
        const [, account, , name] = workspace.repository.url;
        const cloud = `${workspace.name}-release`;
        const program = Effect.gen(function* () {
            const [runners, integration, stored, managed] = yield* Effect.all(
                [encodeRunners(fleet.ciRunners), findIntegration(account, rows.DOPPLER_IAC_TOKEN), Vault(fleet, rows.OP_SERVICE_ACCOUNT_TOKEN), Effect.all(Record.map(fleet.repositories, (row, key) => manage(key, row, key === name ? workspace.description : undefined)))],
                { concurrency: 'unbounded' },
            );
            const [home, platform] = yield* Effect.all([select(managed, name, 'repository row'), select(managed, fleet.platform, 'repository row')]);
            const configs = openConfigs(home.project, home.doppler, ['release', 'deploy']);
            const [release, deploy] = yield* Effect.all([select(home.environments, 'release', 'environment'), select(home.environments, 'deploy', 'environment')]);
            const sync = (key: string, args: Pick<SecretsSyncGithubActionsArgs, 'project' | 'config' | 'repoName' | 'environmentName'>) =>
                new SecretsSyncGithubActions(key, { integration, syncTarget: 'repo', deleteBehavior: 'delete_from_target', ...args }, { aliases: [{ type: 'doppler:secretsSync/githubActions:GithubActions' }] }).config;

            const stores = Record.map(caches, (plan, role) => Store(`${buckets[role]}-r2`, { accountId, buckets: [[buckets[role], plan]], access: ['Read', 'Write'], title: `${buckets[role]} R2` }));
            const login = ({ accessKeyId, secretAccessKey, endpoint }: ReturnType<typeof Store>) => ({ category: 'login', username: accessKeyId, password: secretAccessKey, url: endpoint.origin });
            const pins = getSecretsOutput({ project: platform.doppler, config: platform.configs.ci }).map.apply(readPins);
            const repositories = Record.map(managed, ({ project, repository, doppler, configs: { ci }, environments, branches, alerts, permissions, ciCache }, key) => ({
                alerts,
                permissions,
                branches,
                secrets: Record.map(
                    { NIX_CACHE_R2_ACCESS_KEY: stores.nixCache.accessKeyId, NIX_CACHE_R2_SECRET_KEY: stores.nixCache.secretAccessKey, NIX_CACHE_SIGNING_KEY: secret(rows.NIX_CACHE_SIGNING_KEY) },
                    (value, secretName) => new github.ActionsSecret(`${project}-${secretName}`, { repository, secretName, value }).secretName,
                ),
                variables: Record.map(
                    {
                        CI_RUNNERS: runners,
                        ...Record.mapEntries(
                            Record.filter(fleet.runners, (runner) => runner.repository === key),
                            ({ tempDir }, runner) => [`${runner.toUpperCase()}_RUNNER_TEMP`, tempDir],
                        ),
                        ...(key === name ? { NX_SELF_HOSTED_REMOTE_CACHE_SERVER: fleet.nxCache } : {}),
                    },
                    (value, variableName) => new github.ActionsVariable(`${project}-${variableName}`, { repository, variableName, value }).variableName,
                ),
                ciCache: ciCache
                    ? {
                          secrets: Record.map({ AWS_ACCESS_KEY_ID: stores.ciCache.accessKeyId, AWS_SECRET_ACCESS_KEY: stores.ciCache.secretAccessKey }, (value, secretName) => new Secret(`${project}-ci-cache-${secretName}`, { project: doppler, config: ci, name: secretName, value }).name),
                          variables: Record.map(
                              { RUNS_ON_S3_BUCKET_CACHE: buckets.ciCache, RUNS_ON_S3_BUCKET_ENDPOINT: stores.ciCache.endpoint.origin, RUNS_ON_S3_FORCE_PATH_STYLE: 'true', AWS_REGION: 'auto' },
                              (value, variableName) => new github.ActionsVariable(`${key}-cargo-${variableName}`, { repository, variableName, value }).variableName,
                          ),
                      }
                    : {},
                sync: key === fleet.platform ? [] : [sync(`${project}-ci`, { project: doppler, config: ci, repoName: repository })],
                pins: Option.match(Record.get(environments, 'pins'), {
                    onNone: () => ({}),
                    onSome: (environment) => Record.map(Pins.fields, (_, secretName) => new github.ActionsEnvironmentSecret(`${project}-pins-${secretName}`, { repository, environment, secretName, value: secret(pins.apply(Struct.get(secretName))) }).secretName),
                }),
            }));

            const updates = new R2Bucket(`${name}-updates`, { accountId, name: `${name.toLowerCase()}-updates` }, { protect: true });
            const published = R2Credentials(`${name}-updates-r2`, { buckets: [updates], access: ['Read', 'Write'], title: `${name} updates R2` });
            const { token: acmeToken, ...zone } = Zone(fleet);
            const { item } = secrets.TAILSCALE_WEBHOOK_SECRET;
            const { secret: webhookSecret, ...tailnet } = yield* Tailnet({
                serverTags: fleet.serverTags,
                repository: home.fullName,
                receiver: new StackReference(`${getOrganization()}/${getProject()}/${receiver.cloudStack('production')}`)
                    .requireOutput('receivers')
                    .apply(Schema.decodeUnknownPromise(Schema.Struct({ [item]: Schema.NonEmptyString })))
                    .apply(Struct.get(item)),
            });
            return {
                repository: home.fullName,
                repositories,
                assets: new github.Repository(`${name}-Assets`, { name: `${name}-Assets`, description: `Binary assets ${name} holds as a private submodule`, visibility: 'private', ...Struct.pick(settings, ['allowMergeCommit', 'deleteBranchOnMerge']) }, { protect: true }).fullName,
                items: [stored('NIX_CACHE_R2_ACCESS_KEY', login(stores.nixCache)), stored('NX_CACHE_S3_ACCESS_KEY', login(stores.nxCache)), stored('CLOUDFLARE_DNS_TOKEN', { category: 'password', password: acmeToken }), stored('TAILSCALE_WEBHOOK_SECRET', { category: 'password', password: webhookSecret })],
                release: {
                    sync: sync(`${home.project}-release`, { project: home.doppler, config: configs.release, repoName: home.repository, environmentName: release }),
                    secrets: Record.map({ RCLONE_S3_ACCESS_KEY_ID: published.accessKeyId, RCLONE_S3_SECRET_ACCESS_KEY: published.secretAccessKey }, (value, secretName) => new Secret(`${name}-updates-${secretName}`, { project: home.doppler, config: configs.release, name: secretName, value }).name),
                    feed: new R2CustomDomain(feed, { accountId, bucketName: updates.name, domain: feed, enabled: true, zoneId: getZoneOutput({ filter: { name: feed.split('.').slice(1).join('.') } }).zoneId }).domain,
                },
                deploy: {
                    receiver: new Secret(`${home.project}-deploy-${item}`, { project: home.doppler, config: configs.deploy, name: item, value: webhookSecret }).name,
                    reader: new github.ActionsEnvironmentSecret(`${name}-deploy-DOPPLER_TOKEN`, {
                        repository: home.repository,
                        environment: deploy,
                        secretName: 'DOPPLER_TOKEN',
                        value: new ServiceToken(`${home.project}-deploy-github`, { project: home.doppler, config: configs.deploy, name: 'github-actions', access: 'read' }).key,
                    }).secretName,
                    dispatch: new Webhook(`${home.project}-deploy`, {
                        project: home.doppler,
                        url: interpolate`https://api.github.com/repos/${home.fullName}/dispatches`,
                        authentication: { type: 'Bearer', token: secret(rows.GITHUB_TOKEN) },
                        payload: '{"event_type":"deploy"}',
                        enabledConfigs: [configs.deploy],
                    }).slug,
                },
                zone,
                tailnet,
                federation: yield* Federation(cloud, {
                    name,
                    repoId: home.repoId,
                    repository: home.repository,
                    environments: home.environments,
                    variables: { release: { CHROME_WEB_STORE_PUBLISHER: fleet.chromeWebStore.publisherId, SPARKLE_FEED_BUCKET: updates.name, RCLONE_S3_ENDPOINT: published.endpoint.origin }, deploy: {} },
                }),
            };
        });
        return { program, GOOGLE_PROJECT: cloud };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Repository };
