import { workspaceRoot } from '@nx/devkit';
import { DnsRecord, getZeroTrustOrganizationOutput, getZoneOutput, R2Bucket, R2CustomDomain, Ruleset, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization, ZoneDnssec, ZoneSetting } from '@pulumi/cloudflare';
import { local } from '@pulumi/command';
import doppler from '@pulumi/doppler';
import github from '@pulumi/github';
import { Item, type ItemArgs } from '@pulumi/onepassword';
import { interpolate, jsonStringify, secret } from '@pulumi/pulumi';
import { CertRequest, LocallySignedCert, PrivateKey, SelfSignedCert } from '@pulumi/tls';
import { Xcconfig } from '@rasm/nx-swift/xcconfig';
import { createAccountToken } from '@rasm/web-hosting/deploy/create-account-token.node';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/create-r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/create-r2-credentials.node';
import { Cause, Duration, Effect, Option, Record } from 'effect';
import { HostedApp } from '#/hosted-app';
import { Inventory } from '#/inventory';
import { createRepositories } from '#/repositories';
import { configureTailnet } from '#/tailnet';
import { createWorkloadIdentityFederation } from '#/workload-identity-federation';

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureZone = ({ domain, hosts, publicServices, cloudflare: { accountId } }: Pick<Inventory, 'domain' | 'hosts' | 'publicServices' | 'cloudflare'>) => {
    const { zoneId } = getZoneOutput({ filter: { name: domain } });
    return {
        zoneId,
        dnssec: new ZoneDnssec(domain, { zoneId, status: 'active' }),
        http3: new ZoneSetting(`${domain}-http3`, { zoneId, settingId: 'http3', value: 'on' }),
        services: Record.collect(publicServices, (name, { target, proxied }) => new DnsRecord(name, { zoneId, name, content: target, type: 'CNAME', ttl: 1, proxied })),
        records: Record.collect(hosts, (label, { records, ingress }) => {
            const host = `${label}.${domain}`;
            const common = { zoneId, name: host, ttl: 1, proxied: false };
            return [
                ...Record.toEntries(records).flatMap(([type, contents]) => contents.map((content) => new DnsRecord(`${host}/${content}`, { ...common, type, content }))),
                ...(ingress === null ? [] : [new DnsRecord(`${host}/HTTPS`, { ...common, type: 'HTTPS', data: { priority: 1, target: '.', value: `alpn="${ingress.alpn.join(',')}"${ingress.port === 443 ? '' : ` port=${ingress.port}`}` } })]),
            ];
        }),
        dnsToken: createAccountToken(`${domain}-dns`, { accountId, title: `${domain} DNS edit`, scope: 'com.cloudflare.api.account.zone', permissions: ['DNS Write', 'Zone Read'], resources: [zoneId] }),
    };
};

const createCloudResources = Effect.fnUntraced(function* ({ description, owner, name, project, googleProject, hosted, localDomain }: Readonly<Record<'description' | 'owner' | 'name' | 'project' | 'googleProject' | 'localDomain', string>> & { readonly hosted: readonly string[] }) {
    const inventory = yield* Inventory.read;
    const {
        cloudflare: { accountId, buckets },
        nixCacheUrl: { hostname },
        secretReferences,
    } = inventory;
    const webhooks = yield* HostedApp.readWebhooks(hosted);
    const feedHostname = yield* Xcconfig.read(workspaceRoot, '.config/xcode/app.xcconfig').pipe(
        Effect.flatMap(({ assignments }) =>
            Effect.fromOption(
                Option.flatMapNullishOr(Xcconfig.evaluate(assignments, { unstated: () => '' }).setting('SPARKLE_FEED_URL'), (url) => URL.parse(url)?.hostname),
                () => new Cause.NoSuchElementError('SPARKLE_FEED_URL of app.xcconfig is missing'),
            ),
        ),
    );
    const { zoneId, dnsToken } = configureZone(inventory);
    const { webhookSecrets } = yield* configureTailnet({ ...inventory, repository: `${owner}/${name}`, webhooks });

    // --- [BUCKETS]

    const { nixCache, updates } = Record.map({ nixCache: { key: buckets.nixCache, title: buckets.nixCache }, updates: { key: `${name}-updates`, title: `${name} updates` } }, ({ key, title }) => {
        const bucket = new R2Bucket(key, { accountId, name: key.toLowerCase() }, { protect: true });
        createR2BucketRules(`${key}-lifecycle`, bucket, { abortMultipartUpload: Duration.days(2) });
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

    const { vault, repository, fullName, provider, dopplerProject, configs, environments, sandbox, ...origin } = yield* createRepositories({ owner, name, project, description });

    // --- [IDENTITIES]

    const workloadIdentityFederation = createWorkloadIdentityFederation({
        ...origin,
        project: googleProject,
        provider,
        repository,
        environments: { release: { ...environments.release, variables: { CHROME_WEB_STORE_PUBLISHER: inventory.chromeWebStore.publisherId } }, deploy: { ...environments.deploy, variables: {} } },
    });
    const organization = getZeroTrustOrganizationOutput({ accountId });

    // --- [SANDBOXES]

    const createCommand = (resource: string, args: Pick<local.CommandArgs, 'create' | 'update' | 'delete' | 'stdin'>) => new local.Command(resource, { ...args, environment: sandbox.credentials }).stdout;
    const sandboxEnvironments = Record.map(sandbox.environments, (variables, environment) => {
        const sync = [
            'set -eu',
            `boat env info ${environment} >/dev/null 2>&1 || boat env new ${environment} --safe-for-third-parties false >/dev/null`,
            `id=$(boat env info ${environment} --json | jq -r .environment.id)`,
            `body=$(jq '{safeForThirdParties: false, passSecrets: true, passGithub: false, passSandboxCredentials: false, passAgentsCredentials: false, secretFiles: (if has("DOCKER_AUTH_CONFIG") then [{path: ".docker/config.json", contents: .DOCKER_AUTH_CONFIG}] else [] end), repositories: [], envContents: (to_entries | map("\\(.key)=\\(.value)") | join("\\n"))}')`,
            `response=$(printf '%s' "$body" | curl -fsS -X PUT -H "Authorization: Bearer $BOAT_API_KEY" --json @- "https://boat.dev/api/v1/environments/$id")`,
            `printf '%s' "$response" | jq -e .environment.latestVersionNumber`,
            `boat env upgrade ${environment} >/dev/null`,
        ].join('\n');
        return createCommand(`boat-${environment}`, { create: sync, update: sync, delete: `boat env rm ${environment}`, stdin: jsonStringify(variables) });
    });

    // --- [CERTIFICATES]

    const authorityKey = new PrivateKey(`${localDomain}-ca`, { algorithm: 'ECDSA', ecdsaCurve: 'P256' });
    const rootCertificate = new SelfSignedCert(localDomain, { privateKeyPem: authorityKey.privateKeyPem, isCaCertificate: true, subject: { commonName: localDomain }, allowedUses: ['cert_signing', 'crl_signing'], validityPeriodHours: Duration.toHours(Duration.days(3650)) });
    const leafKey = new PrivateKey(localDomain, { algorithm: 'ECDSA', ecdsaCurve: 'P256' });
    const certificateRequest = new CertRequest(localDomain, { privateKeyPem: leafKey.privateKeyPem, dnsNames: [localDomain, `*.${localDomain}`] });
    const certificate = new LocallySignedCert(localDomain, {
        caCertPem: rootCertificate.certPem,
        caPrivateKeyPem: authorityKey.privateKeyPem,
        certRequestPem: certificateRequest.certRequestPem,
        allowedUses: ['digital_signature', 'server_auth'],
        validityPeriodHours: Duration.toHours(Duration.days(365)),
        earlyRenewalHours: Duration.toHours(Duration.days(30)),
    });

    // --- [OUTPUTS]

    const items = {
        PREVIEW_CA: { category: 'secure_note', noteValue: rootCertificate.certPem },
        NIX_CACHE_R2_ACCESS_KEY: { category: 'login', username: nixCache.accessKeyId, password: nixCache.secretAccessKey, url: nixCache.endpoint.origin },
        CLOUDFLARE_DNS_TOKEN: { category: 'password', password: dnsToken.value },
        NIKS3_TOKEN: { category: 'password', passwordRecipes: [{ length: 64, digits: true, symbols: false }] },
    } satisfies Partial<Record<keyof Inventory['secretReferences'], Omit<ItemArgs, 'vault' | 'title'>>>;
    return {
        repository: fullName,
        preview: Record.collect({ PREVIEW_CERTIFICATE: certificate.certPem, PREVIEW_PRIVATE_KEY: leafKey.privateKeyPem }, (key, value) => new doppler.Secret(`${project}-dev-${key}`, { project: dopplerProject, config: configs.dev.config, name: key, value }).name),
        webhooks: secret(webhookSecrets),
        nixCache: new R2CustomDomain(hostname, { accountId, bucketName: nixCache.bucket.name, domain: hostname, enabled: true, minTls: '1.2', zoneId }).domain,
        nixCacheRules: nixCacheRules.id,
        items: Record.collect(items, (secretName, args) => new Item(secretReferences[secretName].item, { vault, title: secretReferences[secretName].item, ...args }).title),
        accessTeamDomain: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true }).authDomain,
        identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true }).id,
        serviceAccountTokenCreators: workloadIdentityFederation.impersonation.members,
        sandboxes: {
            builder: createCommand('boat-bp-builder', { create: 'boat env info bp-builder >/dev/null 2>&1 || boat env new bp-builder --safe-for-third-parties true >/dev/null', delete: 'boat env rm bp-builder' }),
            environments: sandboxEnvironments,
            telemetry: createCommand('boat-telemetry', { create: `boat telemetry set https://otlp.${inventory.domain}`, delete: 'boat telemetry unset' }),
            runners: createCommand(`boat-ci-${owner}`, { create: `boat ci public ${owner} on --users ${owner}`, delete: `boat ci public ${owner} off` }),
        },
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
