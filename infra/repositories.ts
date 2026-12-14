import github from '@pulumi/github';
import { type Input, jsonStringify, type Output, secret } from '@pulumi/pulumi';
import { Cause, Effect, Option, Record, Schema, Struct } from 'effect';
import type { createBuildCaches } from '#/build-caches';
import type { connectDoppler } from '#/doppler';
import type { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

const mergeSettings = { allowMergeCommit: false, deleteBranchOnMerge: true } as const;

// --- [MODELS] --------------------------------------------------------------------------

const PinsAppCredentials = Schema.Struct(Struct.Record(['PINS_APP_CLIENT_ID', 'PINS_APP_PRIVATE_KEY'], Schema.NonEmptyString));
const decodePinsAppCredentials = Schema.decodeUnknownPromise(PinsAppCredentials);

// --- [OPERATIONS] ----------------------------------------------------------------------

const createVariables = (prefix: string, repository: Input<string>, variables: Record.ReadonlyRecord<string, Input<string>>, aliasPrefix?: string) =>
    Record.map(variables, (value, variableName) => new github.ActionsVariable(`${prefix}-${variableName}`, { repository, variableName, value }, aliasPrefix === undefined ? undefined : { aliases: [{ name: `${aliasPrefix}-${variableName}` }] }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const createRepositories = Effect.fnUntraced(function* ({
    inventory,
    currentName,
    description,
    doppler,
    buildCaches: { nixCache, ciCache, ciCacheReadCredentials },
    nixCacheSigningKey,
}: {
    readonly inventory: Inventory;
    readonly currentName: string;
    readonly description: string;
    readonly doppler: Effect.Success<ReturnType<typeof connectDoppler>>;
    readonly buildCaches: ReturnType<typeof createBuildCaches>;
    readonly nixCacheSigningKey: string;
}) {
    const { doppler: flakeDoppler } = yield* Effect.fromOption(Record.get(inventory.repositories, inventory.flakeRepository), () => new Cause.NoSuchElementError(`Repository row of ${inventory.flakeRepository} is missing`));
    const pinsAppCredentials = doppler.sdk.getSecretsOutput({ project: flakeDoppler.project, config: 'ci' }).map.apply(decodePinsAppCredentials);
    return Record.map(inventory.repositories, ({ doppler: { project, config }, environments: policies, ciCache: usesCiCache }, key) => {
        const isCurrent = key === currentName;
        const options = { protect: true, ignoreChanges: isCurrent ? [] : ['description'] };
        const descriptionArgs = isCurrent ? { description } : {};
        const repository = new github.Repository(
            key,
            {
                name: key,
                ...descriptionArgs,
                visibility: 'public',
                hasIssues: true,
                allowUpdateBranch: true,
                squashMergeCommitTitle: 'PR_TITLE',
                squashMergeCommitMessage: 'PR_BODY',
                ...mergeSettings,
                securityAndAnalysis: { secretScanning: { status: 'disabled' }, secretScanningPushProtection: { status: 'disabled' } },
            },
            options,
        );
        const dopplerProject = new doppler.sdk.Project(project, { name: project, ...descriptionArgs }, options).name;
        const configs = { dev: doppler.createEnvironment(project, dopplerProject, 'dev'), ci: doppler.createEnvironment(project, dopplerProject, 'ci') };
        const createEnvironment = (environment: string, policy: { readonly branchPattern: string } | { readonly tagPattern: string }) => {
            const { environment: created } = new github.RepositoryEnvironment(`${key}-${environment}`, { repository: repository.name, environment, deploymentBranchPolicy: { protectedBranches: false, customBranchPolicies: true } });
            return new github.RepositoryEnvironmentDeploymentPolicy(`${key}-${environment}-${'tagPattern' in policy ? 'tag' : policy.branchPattern}`, { repository: repository.name, environment: created, ...policy }).environment;
        };
        const cacheEnvironment = createEnvironment('cache', { branchPattern: 'main' });
        const environments: Record.ReadonlyRecord<string, Output<string>> = { cache: cacheEnvironment, ...Record.map(policies, (policy, environment) => createEnvironment(environment, policy)) };
        return {
            repository: repository.name,
            fullName: repository.fullName,
            repoId: repository.repoId,
            dopplerProject,
            project,
            environments,
            assets: isCurrent ? new github.Repository(`${key}-Assets`, { name: `${key}-Assets`, description: `Binary assets ${key} reads from its ignored assets folder`, visibility: 'private', ...mergeSettings }, { protect: true }).fullName : undefined,
            ciSecretsSync: key === inventory.flakeRepository ? [] : [doppler.createSecretsSync(`${project}-ci`, { project: dopplerProject, config: configs.ci, repoName: repository.name })],
            branchConfigs: Record.map(
                Record.filter(configs, (_, slug) => config.startsWith(`${slug}_`)),
                (environment) => new doppler.sdk.Config(`${project}-${config}`, { project: dopplerProject, environment, name: config }, { protect: true, aliases: [{ type: 'doppler:index/branchConfig:BranchConfig' }] }),
            ),
            nixCacheSecrets: [
                ['cache', cacheEnvironment] as const,
                ...Record.get(environments, 'registry').pipe(
                    Option.map((environment) => ['registry', environment] as const),
                    Option.toArray,
                ),
            ].flatMap(([environmentName, environment]) =>
                Record.collect(
                    { NIX_CACHE_R2_ACCESS_KEY: nixCache.accessKeyId, NIX_CACHE_R2_SECRET_KEY: nixCache.secretAccessKey, NIX_CACHE_SIGNING_KEY: secret(nixCacheSigningKey) },
                    (secretName, value) => new github.ActionsEnvironmentSecret(`${project}-${environmentName}-${secretName}`, { repository: repository.name, environment, secretName, value }),
                ),
            ),
            pinsAppSecrets: Record.get(environments, 'pins').pipe(
                Option.map((environment) => Record.map(PinsAppCredentials.fields, (_, secretName) => new github.ActionsEnvironmentSecret(`${project}-pins-${secretName}`, { repository: repository.name, environment, secretName, value: secret(pinsAppCredentials.apply(Struct.get(secretName))) }))),
            ),
            variables: createVariables(project, repository.name, {
                CI_RUNNERS: jsonStringify(inventory.ciRunners),
                ...Record.mapEntries(
                    Record.filter(inventory.selfHostedRunners, (runner) => runner.repository === key),
                    ({ tempDir }, runner) => [`${runner.toUpperCase()}_RUNNER_TEMP`, tempDir],
                ),
                ...(isCurrent && { NX_SELF_HOSTED_REMOTE_CACHE_SERVER: inventory.nxCacheUrl }),
            }),
            vulnerabilityAlerts: new github.RepositoryVulnerabilityAlerts(`${key}-vulnerability-alerts`, { repository: repository.name, enabled: false }),
            workflowPermissions: new github.WorkflowRepositoryPermissions(`${key}-workflow-permissions`, { repository: repository.name, defaultWorkflowPermissions: 'read', canApprovePullRequestReviews: true }),
            ciCache: usesCiCache
                ? {
                      readSecrets: Record.map(
                          { AWS_ACCESS_KEY_ID: ciCacheReadCredentials.accessKeyId, AWS_SECRET_ACCESS_KEY: ciCacheReadCredentials.secretAccessKey },
                          (value, secretName) => new doppler.sdk.Secret(`${project}-ci-cache-${secretName}`, { project: dopplerProject, config: configs.ci, name: secretName, value }),
                      ),
                      writeSecrets: Record.map({ AWS_ACCESS_KEY_ID: ciCache.accessKeyId, AWS_SECRET_ACCESS_KEY: ciCache.secretAccessKey }, (value, secretName) => new github.ActionsEnvironmentSecret(`${project}-cache-${secretName}`, { repository: repository.name, environment: cacheEnvironment, secretName, value })),
                      variables: createVariables(`${key}-ci-cache`, repository.name, { RUNS_ON_S3_BUCKET_CACHE: inventory.cloudflare.buckets.ciCache, RUNS_ON_S3_BUCKET_ENDPOINT: ciCache.endpoint.origin, RUNS_ON_S3_FORCE_PATH_STYLE: 'true', AWS_REGION: 'auto' }, `${key}-cargo`),
                  }
                : {},
        };
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createRepositories };
