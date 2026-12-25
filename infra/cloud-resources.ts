import { workspaceRoot } from '@nx/devkit';
import { getZeroTrustOrganizationOutput, R2Bucket, R2CustomDomain, Ruleset, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization } from '@pulumi/cloudflare';
import { local } from '@pulumi/command';
import doppler from '@pulumi/doppler';
import github from '@pulumi/github';
import { getVaultOutput, Item, type ItemArgs } from '@pulumi/onepassword';
import { interpolate, jsonStringify, runtime, secret } from '@pulumi/pulumi';
import { CertRequest, LocallySignedCert, PrivateKey, SelfSignedCert } from '@pulumi/tls';
import { Xcconfig } from '@rasm/nx-swift/xcconfig';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/create-r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/create-r2-credentials.node';
import { Cause, Duration, Effect, Option, Record } from 'effect';
import { HostedApp } from '#/hosted-app';
import { Inventory } from '#/inventory';
import { createRepositories } from '#/repositories';
import { configureTailnet } from '#/tailnet';
import { createWorkloadIdentityFederation } from '#/workload-identity-federation';
import { configureZone } from '#/zone';

// --- [COMPOSITION] ---------------------------------------------------------------------

const createCloudResources = Effect.fnUntraced(function* ({ description, owner, name, project, hosted, localDomain }: Readonly<Record<'description' | 'owner' | 'name' | 'project' | 'localDomain', string>> & { readonly hosted: readonly string[] }) {
    const inventory = yield* Inventory.read;
    const {
        cloudflare: { accountId, buckets },
        nixCacheUrl: { hostname },
        secretReferences,
    } = inventory;
    const receiver = yield* HostedApp.webhook(hosted);
    const feedHostname = yield* Xcconfig.read(workspaceRoot, '.config/xcode/app.xcconfig').pipe(
        Effect.flatMap(({ assignments }) =>
            Effect.fromOption(
                Option.flatMapNullishOr(Xcconfig.evaluate(assignments, { unstated: () => '' }).setting('SPARKLE_FEED_URL'), (url) => URL.parse(url)?.hostname),
                () => new Cause.NoSuchElementError('SPARKLE_FEED_URL of app.xcconfig is missing'),
            ),
        ),
    );
    const { zoneId, dnsToken } = configureZone(inventory);
    const { webhook } = yield* configureTailnet({ ...inventory, repository: `${owner}/${name}`, webhookUrl: receiver.url });

    // --- [BUCKETS]

    const { nixCache, updates } = Record.map({ nixCache: { key: buckets.nixCache, title: buckets.nixCache, rules: { abortMultipartUpload: Duration.days(2) } }, updates: { key: `${name}-updates`, title: `${name} updates`, rules: { abortMultipartUpload: Duration.days(2) } } }, ({ key, title, rules }) => {
        const bucket = new R2Bucket(key, { accountId, name: key.toLowerCase() }, { protect: true });
        createR2BucketRules(`${key}-lifecycle`, bucket, rules);
        return { bucket, ...createR2Credentials(`${key}-r2`, { buckets: [bucket], access: ['Read', 'Write'], title: `${title} R2` }) };
    });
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
                expression: `(http.host eq "${hostname}" and starts_with(http.request.uri.path, "/nar/"))`,
                action: 'set_cache_settings',
                actionParameters: { cache: true, edgeTtl: { mode: 'override_origin', default: Duration.toSeconds(Duration.days(30)), statusCodeTtls: [{ statusCode: 404, value: -1 }] } },
            },
            {
                ref: 'nix_cache_metadata',
                description: 'Cache 200 Nix narinfo and cache info for 300s without caching 404 responses',
                enabled: true,
                expression: `(http.host eq "${hostname}" and (ends_with(http.request.uri.path, ".narinfo") or http.request.uri.path eq "/nix-cache-info"))`,
                action: 'set_cache_settings',
                actionParameters: { cache: true, edgeTtl: { mode: 'bypass_by_default', statusCodeTtls: [{ statusCode: 200, value: Duration.toSeconds(Duration.minutes(5)) }] } },
            },
        ],
    });

    // --- [REPOSITORIES]

    const vault = getVaultOutput({ name: inventory.onePasswordVault }).uuid;
    const { repository, fullName, provider, dopplerProject, configs, environments, sandbox, ...origin } = yield* createRepositories({ owner, name, project, description });

    // --- [IDENTITIES]

    const workloadIdentityFederation = createWorkloadIdentityFederation({ ...origin, project, provider, repository, environments: { release: { ...environments.release, variables: { CHROME_WEB_STORE_PUBLISHER: inventory.chromeWebStore.publisherId } }, deploy: { ...environments.deploy, variables: {} } } });
    const organization = getZeroTrustOrganizationOutput({ accountId });

    // --- [SANDBOXES]

    const createCommand = (resource: string, args: Pick<local.CommandArgs, 'create' | 'stdin'>) => new local.Command(resource, { ...args, environment: sandbox.credentials }, { ignoreChanges: runtime.isDryRun() ? ['environment', 'stdin'] : [] }).stdout;
    const sandboxEnvironments = Record.map(sandbox.environments, (variables, environment) =>
        createCommand(`boat-${environment}`, {
            create: [
                `boat env info ${environment} >/dev/null 2>&1 || boat env new ${environment} --safe-for-third-parties false >/dev/null`,
                `jq '{safeForThirdParties: false, passSecrets: true, passGithub: false, passSandboxCredentials: false, passAgentsCredentials: false, secretFiles: [], repositories: [], envContents: (to_entries | map("\\(.key)=\\(.value)") | join("\\n"))}' | curl -fsS -X PUT -H "Authorization: Bearer $BOAT_API_KEY" --json @- "https://boat.dev/api/v1/environments/$(boat env info ${environment} --json | jq -r .environment.id)" | jq -e .environment.latestVersionNumber`,
            ].join('\n'),
            stdin: jsonStringify(variables),
        }),
    );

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

    const items = {
        PREVIEW_CA: { category: 'secure_note', noteValue: root.certPem },
        NIX_CACHE_R2_ACCESS_KEY: { category: 'login', username: nixCache.accessKeyId, password: nixCache.secretAccessKey, url: nixCache.endpoint.origin },
        CLOUDFLARE_DNS_TOKEN: { category: 'password', password: dnsToken.value },
        NIKS3_TOKEN: { category: 'password', passwordRecipes: [{ length: 64, digits: true, symbols: false }] },
    } satisfies Partial<Record<keyof Inventory['secretReferences'], Omit<ItemArgs, 'vault' | 'title'>>>;
    return {
        repository: fullName,
        preview: Record.collect({ PREVIEW_CERTIFICATE: certificate.certPem, PREVIEW_PRIVATE_KEY: leaf.privateKeyPem }, (key, value) => new doppler.Secret(`${project}-dev-${key}`, { project: dopplerProject, config: configs.dev.config, name: key, value }).name),
        webhooks: secret({ [receiver.variable]: webhook.secret }),
        nixCache: new R2CustomDomain(hostname, { accountId, bucketName: nixCache.bucket.name, domain: hostname, enabled: true, minTls: '1.2', zoneId }).domain,
        nixCacheRules: nixCacheRules.id,
        items: Record.collect(items, (secretName, args) => new Item(secretReferences[secretName].item, { vault, title: secretReferences[secretName].item, ...args }).title),
        accessTeamDomain: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true }).authDomain,
        identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true }).id,
        serviceAccountTokenCreators: workloadIdentityFederation.impersonation.members,
        sandboxes: { environments: sandboxEnvironments, telemetry: createCommand('boat-telemetry', { create: `boat telemetry set https://otlp.${inventory.domain}` }), runners: createCommand(`boat-ci-${owner}`, { create: `boat ci public ${owner} on --users ${owner}` }) },
        release: {
            secrets: Record.collect(
                { RCLONE_S3_ACCESS_KEY_ID: updates.accessKeyId, RCLONE_S3_ENDPOINT: updates.endpoint.origin, RCLONE_S3_PROVIDER: 'Cloudflare', RCLONE_S3_SECRET_ACCESS_KEY: updates.secretAccessKey, SPARKLE_REMOTE: interpolate`:s3:${updates.bucket.name}` },
                (secretName, value) => new doppler.Secret(`${name}-updates-${secretName}`, { project: dopplerProject, config: configs.release.config, name: secretName, value }).name,
            ),
            feed: new R2CustomDomain(feedHostname, { accountId, bucketName: updates.bucket.name, domain: feedHostname, enabled: true, zoneId }).domain,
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
