import github from '@pulumi/github';
import { type Input, jsonStringify, secret } from '@pulumi/pulumi';
import { Array, Cause, Effect, Option, Record, Schema, Struct } from 'effect';
import { connectDoppler } from '#/doppler';
import type { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

const mergeSettings = { allowMergeCommit: false, deleteBranchOnMerge: true } as const;

// --- [MODELS] --------------------------------------------------------------------------

const main = { branchPattern: 'main' };
const PinsAppCredentials = Schema.Struct(Struct.Record(['PINS_APP_CLIENT_ID', 'PINS_APP_PRIVATE_KEY'], Schema.NonEmptyString));
const decodePinsAppCredentials = Schema.decodeUnknownPromise(PinsAppCredentials);

// --- [COMPOSITION] ---------------------------------------------------------------------

const createRepositories = Effect.fnUntraced(function* ({ inventory, current, description, dopplerToken }: { readonly inventory: Inventory; readonly current: Readonly<Record<'name' | 'project', string>> } & Readonly<Record<'description' | 'dopplerToken', string>>) {
    const { flakeRepository } = inventory;
    const definitions: Record.ReadonlyRecord<string, { readonly project: string; readonly policies: Record.ReadonlyRecord<string, { branchPattern: string } | { tagPattern: string }>; readonly pins: boolean; readonly sync: boolean }> = {
        [flakeRepository]: { project: flakeRepository.toLowerCase().replaceAll('_', '-'), policies: { cache: main, pins: main }, pins: true, sync: false },
        [current.name]: { project: current.project, policies: { release: main, deploy: main }, pins: false, sync: true },
        zirbana: { project: 'zirbana', policies: { pins: main, registry: main, release: { tagPattern: 'v*' } }, pins: true, sync: true },
    };
    const integrations = yield* Effect.forEach(Array.dedupe(Record.values(inventory.repositories).map(Struct.get('owner'))), (owner) => Effect.map(connectDoppler({ token: dopplerToken, owner }), (doppler) => ({ owner, doppler, provider: new github.Provider(owner, { owner }) })));
    const accounts = Record.fromIterableWith(integrations, (account) => [account.owner, account]);
    const deployments = yield* Effect.forEach(
        Record.toEntries(inventory.repositories),
        Effect.fnUntraced(function* ([key, { owner, doppler: local }]) {
            const { provider, doppler } = yield* Effect.fromOption(Record.get(accounts, owner), () => new Cause.NoSuchElementError(owner));
            const { project, policies, pins, sync } = yield* Effect.fromOption(Record.get(definitions, key), () => new Cause.NoSuchElementError(`Cloud destinations for ${owner}/${key}`));
            const isCurrent = key === current.name;
            const resource = { provider };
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
                { ...options, provider },
            );
            const dopplerProject = new doppler.sdk.Project(project, { name: project, ...descriptionArgs }, options).name;
            const configs = { dev: doppler.createEnvironment(project, dopplerProject, 'dev'), ci: doppler.createEnvironment(project, dopplerProject, 'ci') };
            const environments = Record.map(policies, (restriction, environment) => {
                const { environment: created } = new github.RepositoryEnvironment(`${key}-${environment}`, { repository: repository.name, environment, deploymentBranchPolicy: { protectedBranches: false, customBranchPolicies: true } }, resource);
                return new github.RepositoryEnvironmentDeploymentPolicy(`${key}-${environment}-${'tagPattern' in restriction ? 'tag' : restriction.branchPattern}`, { repository: repository.name, environment: created, ...restriction }, resource).environment;
            });
            const variables: Record.ReadonlyRecord<string, Input<string>> = {
                ...(sync && { CI_RUNNERS: jsonStringify(inventory.ciRunners) }),
                ...Record.mapEntries(
                    Record.filter(inventory.selfHostedRunners, (runner) => runner.repository === key),
                    ({ root, workDir, extraLabels }, runner) => [`${runner.toUpperCase()}_RUNNER`, jsonStringify({ root, temp: `${workDir.replaceAll('%N', '{0}')}/_temp`, labels: ['self-hosted', ...extraLabels] })],
                ),
                ...(isCurrent && { NX_SELF_HOSTED_REMOTE_CACHE_SERVER: inventory.nxCacheUrl }),
            };
            return {
                key,
                provider,
                doppler,
                resource,
                pins,
                repository: repository.name,
                fullName: repository.fullName,
                repoId: repository.repoId,
                dev: configs.dev,
                dopplerProject,
                project,
                environments,
                assets: isCurrent ? new github.Repository(`${key}-Assets`, { name: `${key}-Assets`, description: `Binary assets ${key} reads from its ignored assets folder`, visibility: 'private', ...mergeSettings }, { protect: true, provider }).fullName : undefined,
                ciSecretsSync: sync ? [doppler.createSecretsSync(`${project}-ci`, { project: dopplerProject, config: configs.ci, repoName: repository.name })] : [],
                branchConfigs: Record.map(
                    Record.filter(configs, (_, slug) => local?.config.startsWith(`${slug}_`) ?? false),
                    (environment) => new doppler.sdk.Config(`${project}-${local?.config}`, { project: dopplerProject, environment, name: local?.config ?? project }, { protect: true, aliases: [{ type: 'doppler:index/branchConfig:BranchConfig' }] }),
                ),
                variables: Record.map(variables, (value, variableName) => new github.ActionsVariable(`${project}-${variableName}`, { repository: repository.name, variableName, value }, resource)),
                vulnerabilityAlerts: new github.RepositoryVulnerabilityAlerts(`${key}-vulnerability-alerts`, { repository: repository.name, enabled: false }, resource),
                workflowPermissions: new github.WorkflowRepositoryPermissions(`${key}-workflow-permissions`, { repository: repository.name, defaultWorkflowPermissions: 'read', canApprovePullRequestReviews: true }, resource),
            };
        }),
    );
    const publisher = yield* Effect.fromOption(
        Array.findFirst(deployments, (repo) => repo.key === inventory.flakeRepository),
        () => new Cause.NoSuchElementError(inventory.flakeRepository),
    );
    const pins = publisher.doppler.sdk.getSecretsOutput({ project: publisher.dopplerProject, config: 'ci' }).map.apply(decodePinsAppCredentials);
    return Record.fromIterableWith(deployments, (repo) => [
        repo.key,
        {
            ...repo,
            pinsAppSecrets: repo.pins
                ? Record.get(repo.environments, 'pins').pipe(
                      Option.map((environment) => Record.map(PinsAppCredentials.fields, (_, secretName) => new github.ActionsEnvironmentSecret(`${repo.project}-pins-${secretName}`, { repository: repo.repository, environment, secretName, value: secret(pins.apply(Struct.get(secretName))) }, repo.resource))),
                  )
                : Option.none(),
        },
    ]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createRepositories };
