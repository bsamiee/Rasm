import { workspaceRoot } from '@nx/devkit';
import { DnsRecord, getZeroTrustOrganizationOutput, getZoneOutput, R2Bucket, R2CustomDomain, Ruleset, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization, ZoneDnssec, ZoneSetting } from '@pulumi/cloudflare';
import { local } from '@pulumi/command';
import doppler from '@pulumi/doppler';
import github from '@pulumi/github';
import { Item, type ItemArgs } from '@pulumi/onepassword';
import { all, interpolate, jsonStringify, secret } from '@pulumi/pulumi';
import { CertRequest, LocallySignedCert, PrivateKey, SelfSignedCert } from '@pulumi/tls';
import { Xcconfig } from '@rasm/nx-swift/xcconfig';
import { createAccountToken } from '@rasm/web-hosting/deploy/create-account-token.node';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/create-r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/create-r2-credentials.node';
import { Cause, Duration, Effect, Option, Record, Struct } from 'effect';
import { HostedApp } from '#/hosted-app';
import type { Inventory } from '#/inventory';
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

const createCloudResources = Effect.fnUntraced(function* (inventory: Inventory, { googleProject, hosted, localDomain, ...source }: Parameters<typeof createRepositories>[1] & { readonly googleProject: string; readonly localDomain: string; readonly hosted: readonly string[] }) {
    const { name, owner, project } = source;
    const {
        cloudflare: { accountId, buckets },
        nixCacheUrl: { hostname },
        secretReferences,
    } = inventory;
    const webhooks = yield* HostedApp.readWebhooks(hosted);
    const { assignments } = yield* Xcconfig.read(workspaceRoot, '.config/xcode/app.xcconfig');
    const feedHostname = yield* Effect.fromOption(
        Option.flatMapNullishOr(Xcconfig.evaluate(assignments, { unstated: () => '' }).setting('SPARKLE_FEED_URL'), (url) => URL.parse(url)?.hostname),
        () => new Cause.NoSuchElementError('SPARKLE_FEED_URL of app.xcconfig is missing'),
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
            { ref: 'nix_cache_nar', description: 'Cache immutable Nix NAR archives for 30 days without caching 404 responses', path: 'starts_with(http.request.uri.path, "/nar/")', edgeTtl: { mode: 'override_origin', default: Duration.toSeconds(Duration.days(30)), statusCodeTtls: [{ statusCode: 404, value: -1 }] } },
            {
                ref: 'nix_cache_metadata',
                description: 'Cache 200 Nix narinfo and cache info for 300s without caching 404 responses',
                path: '(ends_with(http.request.uri.path, ".narinfo") or http.request.uri.path eq "/nix-cache-info")',
                edgeTtl: { mode: 'bypass_by_default', statusCodeTtls: [{ statusCode: 200, value: Duration.toSeconds(Duration.minutes(5)) }] },
            },
        ].map(({ path, edgeTtl, ...rule }) => ({ ...rule, enabled: true, expression: `(http.host eq "${hostname}" and ${path})`, action: 'set_cache_settings', actionParameters: { cache: true, edgeTtl } })),
    });

    // --- [REPOSITORIES]

    const resources = yield* createRepositories(inventory, source);
    const { vault, repository, provider, dopplerProject, configs, environments, secretValue } = resources;

    // --- [IDENTITIES]

    const serviceAccountTokenCreators = createWorkloadIdentityFederation(resources, googleProject, inventory.chromeWebStore);
    const organization = getZeroTrustOrganizationOutput({ accountId });

    // --- [SANDBOXES]

    const boat = (resource: string, args: local.CommandArgs) => new local.Command(`boat-${resource}`, { ...args, environment: { BOAT_API_KEY: secretValue('BOAT_API_KEY') } }).stdout;
    const ensure = (environment: string) => `set -eu
list=$(boat env list --json </dev/null)
id=$(printf '%s' "$list" | jq -r '.environments[] | select(.name == "${environment}") | .id')
[ -n "$id" ] || boat env new ${environment} --safe-for-third-parties true </dev/null >/dev/null`;
    const builder = 'bp-builder';
    const sandboxSecrets = Record.map(configs.sandbox.secrets, Struct.get('computed'));
    const sandboxes = Record.map({ [project]: Struct.omit(sandboxSecrets, ['AGENT_INSTRUCTIONS']), zirbana: Struct.pick(sandboxSecrets, ['DOCKER_AUTH_CONFIG', 'SCCACHE_WEBDAV_PASSWORD']) }, (variables, environment) => {
        const sync = `${ensure(environment)}
[ -n "$id" ] || id=$(boat env info ${environment} --json </dev/null | jq -er .environment.id)
curl -fsS -X PUT -H "Authorization: Bearer $BOAT_API_KEY" --json @- "\${BOAT_API_URL:-https://boat.dev/api/v1}/environments/$id" >/dev/null
boat env upgrade ${environment} >/dev/null`;
        const envContents = all(variables).apply((values) => Record.collect(values, (key, value) => `${key}=${value}`).join('\n'));
        const stdin = jsonStringify({ safeForThirdParties: false, passSecrets: true, passGithub: false, passSandboxCredentials: false, passAgentsCredentials: false, secretFiles: [{ path: '.docker/config.json', contents: variables.DOCKER_AUTH_CONFIG }], repositories: [], envContents });
        return boat(environment, { create: sync, update: sync, delete: `boat env rm ${environment}`, stdin });
    });

    // --- [CERTIFICATES]

    const issueKey = (resource: string) => new PrivateKey(resource, { algorithm: 'ECDSA', ecdsaCurve: 'P256' }).privateKeyPem;
    const authorityKey = issueKey(`${localDomain}-ca`);
    const rootCertificate = new SelfSignedCert(localDomain, { privateKeyPem: authorityKey, isCaCertificate: true, subject: { commonName: localDomain }, allowedUses: ['cert_signing', 'crl_signing'], validityPeriodHours: Duration.toHours(Duration.days(3650)) });
    const leafKey = issueKey(localDomain);
    const certificateRequest = new CertRequest(localDomain, { privateKeyPem: leafKey, dnsNames: [localDomain, `*.${localDomain}`] });
    const certificate = new LocallySignedCert(localDomain, {
        caCertPem: rootCertificate.certPem,
        caPrivateKeyPem: authorityKey,
        certRequestPem: certificateRequest.certRequestPem,
        allowedUses: ['digital_signature', 'server_auth'],
        validityPeriodHours: Duration.toHours(Duration.days(365)),
        earlyRenewalHours: Duration.toHours(Duration.days(30)),
    });

    // --- [OUTPUTS]

    const publish = (bucket: R2Bucket, domain: string, minTls?: string) => new R2CustomDomain(domain, { accountId, bucketName: bucket.name, domain, enabled: true, minTls, zoneId }).domain;
    const readToken = (config: keyof typeof configs, tokenName: string, suffix = tokenName) => new doppler.ServiceToken(`${project}-${config}-${suffix}`, { project: dopplerProject, config: configs[config].config, name: tokenName, access: 'read' }).key;
    const items = {
        PREVIEW_CA: { category: 'secure_note', noteValue: rootCertificate.certPem },
        NIX_CACHE_R2_ACCESS_KEY: { category: 'login', username: nixCache.accessKeyId, password: nixCache.secretAccessKey, url: nixCache.endpoint.origin },
        CLOUDFLARE_DNS_TOKEN: { category: 'password', password: dnsToken.value },
        NIKS3_TOKEN: { category: 'password', passwordRecipes: [{ length: 64, digits: true, symbols: false }] },
    } satisfies Partial<Record<keyof Inventory['secretReferences'], Omit<ItemArgs, 'vault' | 'title'>>>;
    return {
        repository: repository.fullName,
        preview: Record.collect({ PREVIEW_CERTIFICATE: certificate.certPem, PREVIEW_PRIVATE_KEY: leafKey }, (key, value) => new doppler.Secret(`${project}-dev-${key}`, { project: dopplerProject, config: configs.dev.config, name: key, value }).name),
        webhooks: secret(webhookSecrets),
        nixCache: publish(nixCache.bucket, hostname, '1.2'),
        nixCacheRules: nixCacheRules.id,
        items: Record.collect(items, (secretName, args) => new Item(secretReferences[secretName].item, { vault, title: secretReferences[secretName].item, ...args }).title),
        accessTeamDomain: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true }).authDomain,
        identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true }).id,
        serviceAccountTokenCreators,
        sandboxes: {
            builder: boat(builder, { create: ensure(builder), delete: `boat env rm ${builder}` }),
            environments: sandboxes,
            telemetry: boat('telemetry', { create: `boat telemetry set ${inventory.otlpUrl}`, delete: 'boat telemetry unset' }),
            runners: boat(`ci-${owner}`, { create: `boat ci public ${owner} on --users ${owner}`, delete: `boat ci public ${owner} off` }),
            token: readToken('sandbox', 'cloud'),
        },
        release: {
            secrets: Record.collect(
                { RCLONE_S3_ACCESS_KEY_ID: updates.accessKeyId, RCLONE_S3_ENDPOINT: updates.endpoint.origin, RCLONE_S3_PROVIDER: 'Cloudflare', RCLONE_S3_SECRET_ACCESS_KEY: updates.secretAccessKey, SPARKLE_REMOTE: interpolate`:s3:${updates.bucket.name}` },
                (secretName, value) => new doppler.Secret(`${name}-updates-${secretName}`, { project: dopplerProject, config: configs.release.config, name: secretName, value }).name,
            ),
            feed: publish(updates.bucket, feedHostname),
        },
        deploy: new github.ActionsEnvironmentSecret(`${name}-deploy-DOPPLER_TOKEN`, { repository: repository.name, environment: environments.deploy.environment, secretName: 'DOPPLER_TOKEN', value: readToken('deploy', 'github-actions', 'github') }, { provider }).secretName,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createCloudResources };
