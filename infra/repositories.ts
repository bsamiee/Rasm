import { local } from '@pulumi/command';
import doppler from '@pulumi/doppler';
import github from '@pulumi/github';
import { type Input, jsonStringify, type Output } from '@pulumi/pulumi';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Config, Effect, Record, Schema, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import type { Inventory } from '#/inventory';

// --- [VALUES] --------------------------------------------------------------------------

const main = { policy: { branchPattern: 'main' }, secrets: [] };
const pins = { ...main, secrets: ['PINS_APP_CLIENT_ID', 'PINS_APP_PRIVATE_KEY'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeIntegrations = HttpClientResponse.schemaBodyJson(Schema.Struct({ integrations: Schema.Array(Schema.Struct({ slug: Schema.NonEmptyString, name: Schema.String, type: Schema.String })) }));

const decodeItems = Schema.decodeEffect(Schema.fromJsonString(Schema.NonEmptyArray(Schema.Struct({ id: Schema.NonEmptyString, title: Schema.String, version: Schema.Int, vault: Schema.Struct({ id: Schema.NonEmptyString }) }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const createRepositories = Effect.fnUntraced(function* (inventory: Inventory, { owner, name, project, description }: Readonly<Record<'owner' | 'name' | 'project' | 'description', string>>) {
    const { integrations } = yield* HttpClientRequest.get('https://api.doppler.com/v3/integrations').pipe(
        HttpClientRequest.bearerToken(yield* Config.NonEmptyString('DOPPLER_IAC_TOKEN')),
        (request) => HttpClient.HttpClient.use((client) => HttpClient.withScope(client).execute(request)),
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap(decodeIntegrations),
        Effect.scoped,
        Effect.provide(FetchHttpClient.layer),
    );
    const integration = yield* Effect.fromOption(
        Array.findFirst(integrations, (item) => item.type === 'github-actions' && item.name === owner),
        () => new Cause.NoSuchElementError(`Doppler GitHub integration of ${owner} is missing`),
    );
    const OP_SERVICE_ACCOUNT_TOKEN = yield* Config.NonEmptyString('OP_SERVICE_ACCOUNT_TOKEN');
    const { stdout } = yield* runProcess(['op', 'item', 'list', '--vault', inventory.onePasswordVault, '--format', 'json'], { env: { OP_SERVICE_ACCOUNT_TOKEN } });
    const items = yield* decodeItems(stdout);
    const itemsByTitle = Map.groupBy(items, ({ title }) => title);
    const values = new Map<string, Map<string, Output<string>>>();
    const secretValue = (title: string, field = 'token') =>
        values.getOrInsertComputed(title, () => new Map()).getOrInsertComputed(field, () => {
            const { id, version, vault } = UndefinedOr.getOrThrowWith(itemsByTitle.get(title)?.[0], () => new Cause.NoSuchElementError(`1Password item ${title} is missing`));
            return new local.Command(field === 'token' ? title : `${title}-${field}`, { create: `op read --no-newline op://${vault.id}/${id}/${field}`, logging: local.Logging.None, triggers: [version] }, { additionalSecretOutputs: ['stdout'] }).stdout;
        });
    const resourceOptions = { provider: new github.Provider(owner, { owner }) };
    const descriptionOptions = (settings: Pick<github.RepositoryArgs, 'description'>) => ({ protect: true, ignoreChanges: settings.description === undefined ? ['description'] : [] });

    // --- [GITHUB]

    const createRepository = <K extends string>(
        key: string,
        { environments, variables, ...settings }: github.RepositoryArgs & { readonly environments: Record.ReadonlyRecord<K, { readonly policy: { readonly branchPattern: string } | { readonly tagPattern: string }; readonly secrets: readonly string[] }>; readonly variables: Record.ReadonlyRecord<string, Input<string>> },
    ) => {
        const prefix = key.toLowerCase().replaceAll('_', '-');
        const repository = new github.Repository(
            key,
            {
                name: key,
                hasIssues: true,
                allowMergeCommit: false,
                allowUpdateBranch: true,
                deleteBranchOnMerge: true,
                squashMergeCommitTitle: 'PR_TITLE',
                squashMergeCommitMessage: 'PR_BODY',
                ...(settings.visibility === undefined && { visibility: 'public', securityAndAnalysis: { secretScanning: { status: 'disabled' }, secretScanningPushProtection: { status: 'disabled' } } }),
                ...settings,
            },
            { ...resourceOptions, ...descriptionOptions(settings) },
        );
        return {
            key,
            ...resourceOptions,
            repository,
            environments: Record.map(environments, ({ policy, secrets }, environment) => {
                const resource = `${key}-${environment}`;
                const target = { repository: repository.name, environment: new github.RepositoryEnvironment(resource, { repository: repository.name, environment, deploymentBranchPolicy: { protectedBranches: false, customBranchPolicies: true } }, resourceOptions).environment };
                return {
                    environment: new github.RepositoryEnvironmentDeploymentPolicy(`${resource}-${'tagPattern' in policy ? 'tag' : policy.branchPattern}`, { ...target, ...policy }, resourceOptions).environment,
                    secrets: secrets.map((secretName) => new github.ActionsEnvironmentSecret(`${prefix}-${environment}-${secretName}`, { ...target, secretName, value: secretValue(secretName) }, resourceOptions)),
                };
            }),
            variables: Record.map(variables, (value, variableName) => new github.ActionsVariable(`${prefix}-${variableName}`, { repository: repository.name, variableName, value }, resourceOptions)),
            vulnerabilityAlerts: new github.RepositoryVulnerabilityAlerts(`${key}-vulnerability-alerts`, { repository: repository.name, enabled: false }, resourceOptions),
            workflowPermissions: new github.WorkflowRepositoryPermissions(`${key}-workflow-permissions`, { repository: repository.name, defaultWorkflowPermissions: 'read', canApprovePullRequestReviews: true }, resourceOptions),
        };
    };

    // --- [DOPPLER]

    const createProject = (slug: string, settings: { readonly description?: string } = {}) => {
        const created = new doppler.Project(slug, { name: slug, ...settings }, descriptionOptions(settings)).name;
        return {
            dopplerProject: created,
            createConfig: <K extends string>(environment: string, secrets: Record.ReadonlyRecord<K, { readonly item?: string; readonly field?: string }>) => {
                const resource = `${slug}-${environment}`;
                const config = new doppler.Environment(resource, { project: created, slug: environment, name: environment }).slug;
                return { config, secrets: Record.map(secrets, ({ item, field }, secretName) => new doppler.Secret(`${resource}-${secretName}`, { project: created, config, name: secretName, value: secretValue(item ?? secretName, field) })) };
            },
        };
    };

    // --- [REPOSITORIES]

    const variables = { CI_RUNNERS: jsonStringify(inventory.ciRunners) };
    const unrestricted = { environments: {}, variables: {} };
    const repositories = Record.map(
        {
            [inventory.flakeRepository]: { environments: { cache: main, pins }, variables },
            [`${name}-Assets`]: { ...unrestricted, visibility: 'private', hasIssues: false, description: `Binary assets ${name} reads from its ignored assets folder` },
            zirbana: { environments: { pins, registry: main, release: { policy: { tagPattern: 'v*' }, secrets: [] } }, variables },
            'mazan-group': { ...unrestricted, visibility: 'private' },
        } satisfies Record.ReadonlyRecord<string, Parameters<typeof createRepository>[1]>,
        (settings, key) => createRepository<string>(key, settings),
    );
    const projects = Record.collect(inventory.repositories, (key, { doppler: dopplerConfig }) =>
        Array.fromNullishOr(key === name ? null : dopplerConfig).map(({ project: slug, config }) => {
            const repo = createProject(slug);
            const dev = repo.createConfig('dev', {});
            return config === 'dev' ? dev : new doppler.Config(`${slug}-${config}`, { project: repo.dopplerProject, environment: dev.config, name: config }, { protect: true });
        }),
    );
    const primary = createRepository(name, { environments: { release: main, deploy: { ...main, secrets: ['NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN'] } }, variables: { ...variables, NX_SELF_HOSTED_REMOTE_CACHE_SERVER: inventory.nxCacheUrl }, description });
    const { dopplerProject, createConfig } = createProject(project, { description });
    const configs = {
        dev: createConfig('dev', Struct.Record(['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY', 'CLOUDFLARE_API_TOKEN', 'DOCKERHUB_TOKEN', 'DOCKERHUB_USERNAME'], {})),
        release: createConfig('release', Struct.Record(['APPLE_DEVELOPMENT_P12', 'APPLE_DEVELOPMENT_P12_PASSWORD', 'ASC_API_ISSUER_ID', 'ASC_API_KEY_ID', 'ASC_API_KEY_P8', 'BLENDER_EXTENSIONS_TOKEN', 'DEVELOPER_ID_P12', 'DEVELOPER_ID_P12_PASSWORD', 'SPARKLE_ED_PRIVATE_KEY', 'YAK_TOKEN'], {})),
        deploy: createConfig('deploy', Struct.Record(['CLOUDFLARE_API_TOKEN', 'DOPPLER_IAC_TOKEN', 'GITHUB_TOKEN', 'OP_SERVICE_ACCOUNT_TOKEN', 'PULUMI_ACCESS_TOKEN', 'TAILSCALE_OAUTH_CLIENT_ID', 'TAILSCALE_OAUTH_CLIENT_SECRET'], {})),
        sandbox: createConfig('sandbox', { ...Struct.Record(['DOCKER_AUTH_CONFIG', 'NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN', 'RHINO_TOKEN'], {}), AGENT_INSTRUCTIONS: { field: 'notesPlain' }, SCCACHE_WEBDAV_PASSWORD: { item: 'NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN' } }),
    };
    return {
        vault: Array.headNonEmpty(items).vault.id,
        ...primary,
        dopplerProject,
        configs,
        project,
        repositories,
        projects,
        secretValue,
        releaseSync: new doppler.SecretsSyncGithubActions(`${project}-release`, {
            integration: integration.slug,
            syncTarget: 'repo',
            deleteBehavior: 'delete_from_target',
            project: dopplerProject,
            config: configs.release.config,
            repoName: primary.repository.name,
            environmentName: primary.environments.release.environment,
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createRepositories };
