import doppler from '@pulumi/doppler';
import github from '@pulumi/github';
import { type Input, jsonStringify, runtime, secret } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Effect, Record, Schema, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

const main = { branchPattern: 'main' };
const pins = { policy: main, secrets: ['PINS_APP_CLIENT_ID', 'PINS_APP_PRIVATE_KEY'] };
const deploy = { policy: main, secrets: ['NX_SELF_HOSTED_REMOTE_CACHE_READ_TOKEN'] };
const configs = {
    ci: [],
    dev: ['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY', 'CLOUDFLARE_API_TOKEN', 'DOCKERHUB_TOKEN', 'DOCKERHUB_USERNAME'],
    release: ['APPLE_DEVELOPMENT_P12', 'APPLE_DEVELOPMENT_P12_PASSWORD', 'ASC_API_ISSUER_ID', 'ASC_API_KEY_ID', 'ASC_API_KEY_P8', 'BLENDER_EXTENSIONS_TOKEN', 'DEVELOPER_ID_P12', 'DEVELOPER_ID_P12_PASSWORD', 'GH_PROJECTS_TOKEN', 'SPARKLE_ED_PRIVATE_KEY', 'YAK_TOKEN'],
    deploy: ['CLOUDFLARE_API_TOKEN', 'DOPPLER_IAC_TOKEN', 'GITHUB_TOKEN', 'OP_SERVICE_ACCOUNT_TOKEN', 'PULUMI_ACCESS_TOKEN', 'TAILSCALE_OAUTH_CLIENT_ID', 'TAILSCALE_OAUTH_CLIENT_SECRET'],
};
const names = Array.dedupe([...pins.secrets, ...deploy.secrets, ...Record.values(configs).flat()]);

// --- [MODELS] --------------------------------------------------------------------------

const decodeIntegrations = HttpClientResponse.schemaBodyJson(Schema.Struct({ integrations: Schema.Array(Schema.Struct({ slug: Schema.NonEmptyString, name: Schema.String, type: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readSecrets = Effect.gen(function* () {
    const { onePasswordVault } = yield* Inventory.read;
    const OP_SERVICE_ACCOUNT_TOKEN = yield* Config.NonEmptyString('OP_SERVICE_ACCOUNT_TOKEN');
    const template = names.map((name) => `{{ op://${onePasswordVault}/${name}/token }}`).join('\f');
    const { stdout } = yield* run(['sh', '-c', 'printf %s "$0" | op inject', template], { env: { OP_SERVICE_ACCOUNT_TOKEN }, extendEnv: true });
    return Record.fromEntries(Array.zip(names, stdout.split('\f')));
}).pipe(Effect.cached, Effect.runSync);
const findIntegration = Effect.fnUntraced(function* (owner: string) {
    const token = yield* Config.NonEmptyString('DOPPLER_IAC_TOKEN');
    const { integrations } = yield* HttpClientRequest.get('https://api.doppler.com/v3/integrations').pipe(
        HttpClientRequest.bearerToken(token),
        (request) => HttpClient.HttpClient.use((client) => HttpClient.withScope(client).execute(request)),
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap(decodeIntegrations),
        Effect.scoped,
        Effect.provide(FetchHttpClient.layer),
    );
    return yield* Effect.fromOption(
        Array.findFirst(integrations, ({ type, name }) => type === 'github-actions' && name === owner),
        () => new Cause.NoSuchElementError(`Doppler GitHub integration of ${owner} is missing`),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createRepositories = Effect.fnUntraced(function* ({ owner, name, project, description }: Readonly<Record<'owner' | 'name' | 'project' | 'description', string>>) {
    const inventory = yield* Inventory.read;
    const { slug: integration } = yield* findIntegration(owner);
    const isPreview = runtime.isDryRun();
    const values = secret(isPreview ? Record.fromIterableWith(names, (secretName) => [secretName, secretName]) : yield* readSecrets);
    const written = { ignoreChanges: isPreview ? ['value'] : [] };
    const resource = { provider: new github.Provider(owner, { owner }) };
    const describe = (settings: { readonly description?: Input<string | undefined> }) => ({ protect: true, ignoreChanges: settings.description === undefined ? ['description'] : [] });

    // --- [GITHUB]

    const createRepository = <K extends string>(
        key: string,
        { environments, variables, ...settings }: github.RepositoryArgs & { readonly environments: Record.ReadonlyRecord<K, { readonly policy: { readonly branchPattern: string } | { readonly tagPattern: string }; readonly secrets: readonly string[] }>; readonly variables: Record.ReadonlyRecord<string, Input<string>> },
    ) => {
        const prefix = key.toLowerCase().replaceAll('_', '-');
        const adopted = key === 'mazan-group' && { import: key, ignoreChanges: ['description', 'allowMergeCommit', 'allowUpdateBranch', 'deleteBranchOnMerge', 'squashMergeCommitTitle', 'squashMergeCommitMessage'] };
        const {
            name: repository,
            fullName,
            repoId,
        } = new github.Repository(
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
            { ...resource, ...describe(settings), ...adopted },
        );
        const runners = Record.mapEntries(
            Record.filter(inventory.selfHostedRunners, (runner) => runner.repository === key),
            ({ root, workDir, extraLabels }, runner) => [`${runner.toUpperCase()}_RUNNER`, jsonStringify({ root, temp: `${workDir.replaceAll('%N', '{0}')}/_temp`, labels: ['self-hosted', ...extraLabels] })],
        );
        return {
            key,
            ...resource,
            repository,
            fullName,
            repoId,
            environments: Record.map(environments, ({ policy, secrets }, environment) => {
                const { environment: created } = new github.RepositoryEnvironment(`${key}-${environment}`, { repository, environment, deploymentBranchPolicy: { protectedBranches: false, customBranchPolicies: true } }, resource);
                return {
                    environment: new github.RepositoryEnvironmentDeploymentPolicy(`${key}-${environment}-${'tagPattern' in policy ? 'tag' : policy.branchPattern}`, { repository, environment: created, ...policy }, resource).environment,
                    secrets: secrets.map((secretName) => new github.ActionsEnvironmentSecret(`${prefix}-${environment}-${secretName}`, { repository, environment: created, secretName, value: values.apply(Struct.get(secretName)) }, { ...resource, ...written })),
                };
            }),
            variables: Record.map<string, Input<string>, github.ActionsVariable>({ ...variables, ...runners }, (value, variableName) => new github.ActionsVariable(`${prefix}-${variableName}`, { repository, variableName, value }, resource)),
            vulnerabilityAlerts: new github.RepositoryVulnerabilityAlerts(`${key}-vulnerability-alerts`, { repository, enabled: false }, resource),
            workflowPermissions: new github.WorkflowRepositoryPermissions(`${key}-workflow-permissions`, { repository, defaultWorkflowPermissions: 'read', canApprovePullRequestReviews: true }, resource),
        };
    };

    // --- [DOPPLER]

    const createProject = <K extends string>(slug: string, projectConfigs: Record.ReadonlyRecord<K, readonly string[]>, settings: { readonly description?: string } = {}) => {
        const { name: dopplerProject } = new doppler.Project(slug, { name: slug, ...settings }, describe(settings));
        return {
            dopplerProject,
            configs: Record.map(projectConfigs, (secrets, environment) => {
                const config = new doppler.Environment(`${slug}-${environment}`, { project: dopplerProject, slug: environment, name: environment }).slug;
                return { config, secrets: secrets.map((secretName) => new doppler.Secret(`${slug}-${environment}-${secretName}`, { project: dopplerProject, config, name: secretName, value: values.apply(Struct.get(secretName)) }, written)) };
            }),
        };
    };

    // --- [REPOSITORIES]

    const variables = { CI_RUNNERS: jsonStringify(inventory.ciRunners) };
    const unrestricted = { environments: {}, variables: {} };
    const repositories = {
        [inventory.flakeRepository]: createRepository(inventory.flakeRepository, { environments: { cache: { policy: main, secrets: [] }, pins }, variables: {} }),
        [`${name}-Assets`]: createRepository(`${name}-Assets`, { ...unrestricted, visibility: 'private', hasIssues: false, description: `Binary assets ${name} reads from its ignored assets folder` }),
        zirbana: createRepository('zirbana', { environments: { pins, registry: { policy: main, secrets: [] }, release: { policy: { tagPattern: 'v*' }, secrets: [] } }, variables }),
        'mazan-group': createRepository('mazan-group', { ...unrestricted, visibility: 'private' }),
    };
    const projects = Record.collect(inventory.repositories, (key, { doppler: local }) =>
        Array.fromNullishOr(key === name ? null : local).map(({ project: slug, config }) => {
            const { dopplerProject, configs: created } = createProject(slug, { ci: [], dev: [] });
            return config in created ? created : new doppler.Config(`${slug}-${config}`, { project: dopplerProject, environment: created.dev.config, name: config }, { protect: true });
        }),
    );
    const repository = createRepository(name, { environments: { release: { policy: main, secrets: [] }, deploy }, variables: { ...variables, NX_SELF_HOSTED_REMOTE_CACHE_SERVER: inventory.nxCacheUrl }, description });
    const secrets = createProject(project, configs, { description });
    return {
        ...repository,
        ...secrets,
        project,
        repositories,
        projects,
        releaseSync: new doppler.SecretsSyncGithubActions(`${project}-release`, {
            integration,
            syncTarget: 'repo',
            deleteBehavior: 'delete_from_target',
            project: secrets.dopplerProject,
            config: secrets.configs.release.config,
            repoName: repository.repository,
            environmentName: repository.environments.release.environment,
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createRepositories };
