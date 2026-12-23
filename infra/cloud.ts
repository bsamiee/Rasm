import { workspaceRoot } from '@nx/devkit';
import { getZeroTrustOrganizationOutput, R2Bucket, R2CustomDomain, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization } from '@pulumi/cloudflare';
import doppler from '@pulumi/doppler';
import github from '@pulumi/github';
import { getVaultOutput, Item, type ItemArgs } from '@pulumi/onepassword';
import { interpolate, secret } from '@pulumi/pulumi';
import { CertRequest, LocallySignedCert, PrivateKey, SelfSignedCert } from '@pulumi/tls';
import { Xcconfig } from '@rasm/nx/xcconfig';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Cause, Duration, Effect, Option, Record } from 'effect';
import { createBuildCaches } from '#/build-caches';
import { Hosting } from '#/hosting';
import { Inventory } from '#/inventory';
import { createRepositories } from '#/repositories';
import { configureTailnet } from '#/tailnet';
import { createWorkloadIdentityFederation } from '#/workload-identity-federation';
import { configureZone } from '#/zone';

// --- [COMPOSITION] ---------------------------------------------------------------------

const createCloudResources = Effect.fnUntraced(function* ({ description, owner, name, project, hosting, localDomain }: Readonly<Record<'description' | 'owner' | 'name' | 'project' | 'localDomain', string>> & { readonly hosting: readonly string[] }) {
    const inventory = yield* Inventory.read;
    const {
        cloudflare: { accountId },
        secretReferences,
    } = inventory;
    const receiver = yield* Hosting.webhook(hosting);
    const feedHostname = yield* Xcconfig.setting(workspaceRoot, '.config/xcode/app.xcconfig', 'SPARKLE_FEED_URL').pipe(
        Effect.flatMap((feed) =>
            Effect.fromOption(
                Option.flatMapNullishOr(feed, (url) => URL.parse(url)?.hostname),
                () => new Cause.NoSuchElementError('SPARKLE_FEED_URL of app.xcconfig is missing'),
            ),
        ),
    );
    const { zoneId, dnsToken } = configureZone(inventory);
    const { webhook } = yield* configureTailnet({ ...inventory, repository: `${owner}/${name}`, webhookUrl: receiver.url });
    const buildCaches = createBuildCaches({ ...inventory, zoneId });

    // --- [REPOSITORIES]

    const vault = getVaultOutput({ name: inventory.onePasswordVault }).uuid;
    const { repository, fullName, provider, dopplerProject, configs, environments, ...origin } = yield* createRepositories({ owner, name, project, description });

    // --- [UPDATES]

    const updatesBucket = new R2Bucket(`${name}-updates`, { accountId, name: `${name.toLowerCase()}-updates` }, { protect: true });
    createR2BucketRules(`${name}-updates-lifecycle`, updatesBucket, { abortMultipartUpload: Duration.days(2) });
    const updatesCredentials = createR2Credentials(`${name}-updates-r2`, { buckets: [updatesBucket], access: ['Read', 'Write'], title: `${name} updates R2` });

    // --- [IDENTITIES]

    const workloadIdentityFederation = createWorkloadIdentityFederation({
        ...origin,
        project,
        provider,
        repository,
        environments: {
            release: { ...environments.release, variables: { CHROME_WEB_STORE_PUBLISHER: inventory.chromeWebStore.publisherId } },
            deploy: { ...environments.deploy, variables: {} },
        },
    });
    const organization = getZeroTrustOrganizationOutput({ accountId });

    // --- [CERTIFICATES]

    const authority = new PrivateKey(`${localDomain}-ca`, { algorithm: 'ECDSA', ecdsaCurve: 'P256' });
    const root = new SelfSignedCert(localDomain, { privateKeyPem: authority.privateKeyPem, isCaCertificate: true, subject: { commonName: localDomain }, allowedUses: ['cert_signing', 'crl_signing'], validityPeriodHours: Duration.toHours(Duration.days(3650)) });
    const leaf = new PrivateKey(localDomain, { algorithm: 'ECDSA', ecdsaCurve: 'P256' });
    const request = new CertRequest(localDomain, { privateKeyPem: leaf.privateKeyPem, dnsNames: [localDomain, `*.${localDomain}`] });
    const certificate = new LocallySignedCert(localDomain, {
        caCertPem: root.certPem,
        caPrivateKeyPem: authority.privateKeyPem,
        certRequestPem: request.certRequestPem,
        allowedUses: ['digital_signature', 'server_auth'],
        validityPeriodHours: Duration.toHours(Duration.days(365)),
        earlyRenewalHours: Duration.toHours(Duration.days(30)),
    });

    // --- [OUTPUTS]

    const createLoginItem = ({ accessKeyId, secretAccessKey, endpoint }: Pick<ReturnType<typeof createR2Credentials>, 'accessKeyId' | 'secretAccessKey' | 'endpoint'>) => ({ category: 'login', username: accessKeyId, password: secretAccessKey, url: endpoint.origin });
    const items = {
        PREVIEW_CA: { category: 'secure_note', noteValue: root.certPem },
        NIX_CACHE_R2_ACCESS_KEY: createLoginItem(buildCaches.nixCache),
        NX_CACHE_S3_ACCESS_KEY: createLoginItem(buildCaches.nxCache),
        CLOUDFLARE_DNS_TOKEN: { category: 'password', password: dnsToken.value },
        NIKS3_TOKEN: { category: 'password', passwordRecipes: [{ length: 64, digits: true, symbols: false }] },
    } satisfies Partial<Record<keyof Inventory['secretReferences'], Omit<ItemArgs, 'vault' | 'title'>>>;
    return {
        repository: fullName,
        preview: Record.collect({ PREVIEW_CERTIFICATE: certificate.certPem, PREVIEW_PRIVATE_KEY: leaf.privateKeyPem }, (key, value) => new doppler.Secret(`${project}-dev-${key}`, { project: dopplerProject, config: configs.dev.config, name: key, value }).name),
        pendingReceiver: webhook.endpointUrl.apply((url) => (url === receiver.url ? '' : receiver.name)),
        webhooks: secret({ [receiver.variable]: webhook.secret }),
        nixCache: buildCaches.nixCacheDomain.domain,
        nixCacheRules: buildCaches.nixCacheRules.id,
        items: Record.collect(items, (secretName, args) => new Item(secretReferences[secretName].item, { vault, title: secretReferences[secretName].item, ...args }).title),
        accessTeamDomain: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true }).authDomain,
        identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true }).id,
        serviceAccountTokenCreators: workloadIdentityFederation.impersonation.members,
        release: {
            secrets: Record.collect(
                { RCLONE_S3_ACCESS_KEY_ID: updatesCredentials.accessKeyId, RCLONE_S3_ENDPOINT: updatesCredentials.endpoint.origin, RCLONE_S3_PROVIDER: 'Cloudflare', RCLONE_S3_SECRET_ACCESS_KEY: updatesCredentials.secretAccessKey, SPARKLE_REMOTE: interpolate`:s3:${updatesBucket.name}` },
                (secretName, value) => new doppler.Secret(`${name}-updates-${secretName}`, { project: dopplerProject, config: configs.release.config, name: secretName, value }).name,
            ),
            feed: new R2CustomDomain(feedHostname, { accountId, bucketName: updatesBucket.name, domain: feedHostname, enabled: true, zoneId }).domain,
        },
        deploy: new github.ActionsEnvironmentSecret(
            `${name}-deploy-DOPPLER_TOKEN`,
            { repository, environment: environments.deploy.environment, secretName: 'DOPPLER_TOKEN', value: new doppler.ServiceToken(`${project}-deploy-github`, { project: dopplerProject, config: configs.deploy.config, name: 'github-actions', access: 'read' }).key },
            { provider },
        ).secretName,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createCloudResources };
