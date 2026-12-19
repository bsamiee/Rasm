import { workspaceRoot } from '@nx/devkit';
import { getZeroTrustOrganizationOutput, R2Bucket, R2CustomDomain, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization } from '@pulumi/cloudflare';
import github from '@pulumi/github';
import { getVaultOutput, Item, type ItemArgs } from '@pulumi/onepassword';
import { interpolate, secret } from '@pulumi/pulumi';
import { Xcconfig } from '@rasm/nx/xcconfig';
import { run } from '@rasm/process/child/run';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Cause, Config, Duration, Effect, Option, Record, Schema, Struct } from 'effect';
import { createBuildCaches } from '#/build-caches';
import { connectDoppler } from '#/doppler';
import { Hosting } from '#/hosting';
import { Inventory } from '#/inventory';
import { createRepositories } from '#/repositories';
import { configureTailnet } from '#/tailnet';
import { createWorkloadIdentityFederation } from '#/workload-identity-federation';
import { configureZone } from '#/zone';

// --- [MODELS] --------------------------------------------------------------------------

const deployCredentials = Schema.Struct(Struct.Record(['DOPPLER_IAC_TOKEN', 'GITHUB_TOKEN', 'OP_SERVICE_ACCOUNT_TOKEN'], Schema.NonEmptyString)).pipe(Config.schema);

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireValue = <A>(found: Option.Option<A>, subject: string) => Effect.fromOption(found, () => new Cause.NoSuchElementError(`${subject} is missing`));

// --- [COMPOSITION] ---------------------------------------------------------------------

const createCloudResources = Effect.fnUntraced(function* ({ description, owner, name, googleProject }: Readonly<Record<'description' | 'owner' | 'name' | 'googleProject', string>>) {
    const inventory = yield* Inventory.read;
    const {
        cloudflare: { accountId },
        secretReferences,
    } = inventory;
    const { DOPPLER_IAC_TOKEN, GITHUB_TOKEN, OP_SERVICE_ACCOUNT_TOKEN } = yield* deployCredentials;
    const nixCacheSigningKey = yield* run(['op', 'read', '--no-newline', secretReferences.NIX_CACHE_SIGNING_KEY.ref], { env: { OP_SERVICE_ACCOUNT_TOKEN }, extendEnv: true }).pipe(Effect.map(Struct.get('stdout')));
    const doppler = yield* connectDoppler({ token: DOPPLER_IAC_TOKEN, owner });
    const feedHostname = yield* Xcconfig.setting(workspaceRoot, '.config/xcode/app.xcconfig', 'SPARKLE_FEED_URL').pipe(
        Effect.flatMap((feed) =>
            requireValue(
                Option.flatMapNullishOr(feed, (url) => URL.parse(url)?.hostname),
                'SPARKLE_FEED_URL of app.xcconfig',
            ),
        ),
    );
    const { zoneId, dnsToken } = configureZone(inventory);
    const { webhook } = yield* configureTailnet({ ...inventory, repository: `${owner}/${name}`, webhookUrl: yield* Hosting.findWebhookUrl(secretReferences.TAILSCALE_WEBHOOK_SECRET.item) });
    const buildCaches = createBuildCaches({ ...inventory, zoneId });

    // --- [REPOSITORIES]

    const repositories = yield* createRepositories({ inventory, currentName: name, description, doppler, buildCaches, nixCacheSigningKey });
    const currentRepository = yield* requireValue(Record.get(repositories, name), `Repository row of ${name}`);
    const releaseEnvironment = yield* requireValue(Record.get(currentRepository.environments, 'release'), `Release environment of ${name}`);
    const deployEnvironment = yield* requireValue(Record.get(currentRepository.environments, 'deploy'), `Deploy environment of ${name}`);
    const configs = { release: doppler.createEnvironment(currentRepository.project, currentRepository.dopplerProject, 'release'), deploy: doppler.createEnvironment(currentRepository.project, currentRepository.dopplerProject, 'deploy') };

    // --- [ACCOUNTS]

    const updatesBucket = new R2Bucket(`${name}-updates`, { accountId, name: `${name.toLowerCase()}-updates` }, { protect: true });
    createR2BucketRules(`${name}-updates-lifecycle`, updatesBucket, { abortMultipartUpload: Duration.days(2) });
    const updatesCredentials = createR2Credentials(`${name}-updates-r2`, { buckets: [updatesBucket], access: ['Read', 'Write'], title: `${name} updates R2` });
    const workloadIdentityFederation = createWorkloadIdentityFederation(googleProject, {
        repositoryName: name,
        repoId: currentRepository.repoId,
        repository: currentRepository.repository,
        environments: {
            release: { environment: releaseEnvironment, variables: { CHROME_WEB_STORE_PUBLISHER: inventory.chromeWebStore.publisherId, SPARKLE_REMOTE: interpolate`:s3:${updatesBucket.name}`, RCLONE_S3_PROVIDER: 'Cloudflare', RCLONE_S3_ENDPOINT: updatesCredentials.endpoint.origin } },
            deploy: { environment: deployEnvironment, variables: {} },
        },
    });
    const organization = getZeroTrustOrganizationOutput({ accountId });
    const vault = getVaultOutput({ name: inventory.onePasswordVault }).uuid;
    const createLoginItem = ({ accessKeyId, secretAccessKey, endpoint }: Pick<ReturnType<typeof createR2Credentials>, 'accessKeyId' | 'secretAccessKey' | 'endpoint'>) => ({ category: 'login', username: accessKeyId, password: secretAccessKey, url: endpoint.origin });
    const items = {
        NIX_CACHE_R2_ACCESS_KEY: createLoginItem(buildCaches.nixCache),
        NX_CACHE_S3_ACCESS_KEY: createLoginItem(buildCaches.nxCache),
        CLOUDFLARE_DNS_TOKEN: { category: 'password', password: dnsToken.value },
        TAILSCALE_WEBHOOK_SECRET: { category: 'password', password: webhook.secret },
    } satisfies Partial<Record<keyof Inventory['secretReferences'], Omit<ItemArgs, 'vault' | 'title'>>>;
    return {
        repository: currentRepository.fullName,
        nixCache: buildCaches.nixCacheDomain.domain,
        nixCacheRules: buildCaches.nixCacheRules.id,
        assets: currentRepository.assets,
        items: Record.collect(items, (secretName, args) => new Item(secretReferences[secretName].item, { vault, title: secretReferences[secretName].item, ...args }).title),
        accessTeamDomain: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true, aliases: [{ name: organization.name }] }).authDomain,
        identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true, aliases: [{ name: interpolate`${organization.name}-onetimepin` }] }).id,
        serviceAccountTokenCreators: workloadIdentityFederation.impersonation.members,
        release: {
            sync: doppler.createSecretsSync(`${currentRepository.project}-release`, { project: currentRepository.dopplerProject, config: configs.release, repoName: currentRepository.repository, environmentName: releaseEnvironment }).config,
            secrets: Record.collect(
                { RCLONE_S3_ACCESS_KEY_ID: updatesCredentials.accessKeyId, RCLONE_S3_SECRET_ACCESS_KEY: updatesCredentials.secretAccessKey },
                (secretName, value) => new doppler.sdk.Secret(`${name}-updates-${secretName}`, { project: currentRepository.dopplerProject, config: configs.release, name: secretName, value }).name,
            ),
            feed: new R2CustomDomain(feedHostname, { accountId, bucketName: updatesBucket.name, domain: feedHostname, enabled: true, zoneId }).domain,
        },
        deploy: {
            webhookSecret: new doppler.sdk.Secret(`${currentRepository.project}-deploy-${secretReferences.TAILSCALE_WEBHOOK_SECRET.item}`, { project: currentRepository.dopplerProject, config: configs.deploy, name: secretReferences.TAILSCALE_WEBHOOK_SECRET.item, value: webhook.secret }).name,
            dopplerToken: new github.ActionsEnvironmentSecret(`${name}-deploy-DOPPLER_TOKEN`, {
                repository: currentRepository.repository,
                environment: deployEnvironment,
                secretName: 'DOPPLER_TOKEN',
                value: new doppler.sdk.ServiceToken(`${currentRepository.project}-deploy-github`, { project: currentRepository.dopplerProject, config: configs.deploy, name: 'github-actions', access: 'read' }).key,
            }).secretName,
            dopplerWebhook: new doppler.sdk.Webhook(`${currentRepository.project}-deploy`, {
                project: currentRepository.dopplerProject,
                url: interpolate`https://api.github.com/repos/${currentRepository.fullName}/dispatches`,
                authentication: { type: 'Bearer', token: secret(GITHUB_TOKEN) },
                payload: '{"event_type":"deploy"}',
                enabledConfigs: [configs.deploy],
            }).slug,
        },
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createCloudResources };
