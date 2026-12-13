import { iam, projects, serviceaccount } from '@pulumi/gcp';
import github from '@pulumi/github';
import { type Input, interpolate, type Output } from '@pulumi/pulumi';
import { Effect, Record, Schema, Struct } from 'effect';
import { InfraError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const apis = ['serviceusage', 'cloudresourcemanager', 'iam', 'iamcredentials', 'sts', 'chromewebstore'];
const identities = {
    release: { accountId: 'chrome-web-store', displayName: 'Chrome Web Store publishing', roles: [] },
    deploy: { accountId: 'deploy', displayName: 'Stack deploys', roles: ['roles/browser', 'roles/serviceusage.serviceUsageAdmin', 'roles/iam.workloadIdentityPoolAdmin', 'roles/iam.serviceAccountAdmin'] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodePolicy = Schema.decodeUnknownPromise(Schema.fromJsonString(Schema.Struct({ bindings: Schema.Struct({ role: Schema.String, members: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Federation = Effect.fnUntraced(function* (
    project: string,
    {
        name,
        repoId,
        repository,
        environments,
        variables,
    }: {
        readonly name: string;
        readonly repoId: Input<number>;
        readonly repository: Input<string>;
        readonly environments: Record.ReadonlyRecord<string, Output<string>>;
        readonly variables: Readonly<Record<keyof typeof identities, Record.ReadonlyRecord<string, Input<string>>>>;
    },
) {
    const enabled = apis.map((api) => new projects.Service(`${project}-${api}`, { project, service: `${api}.googleapis.com`, disableOnDestroy: false }));
    const pool = new iam.WorkloadIdentityPool(`${project}-github`, { project, workloadIdentityPoolId: 'github', displayName: 'GitHub Actions' }, { dependsOn: enabled });
    const issuer = new iam.WorkloadIdentityPoolProvider(`${project}-github`, {
        project,
        workloadIdentityPoolId: pool.workloadIdentityPoolId,
        workloadIdentityPoolProviderId: 'github',
        displayName: name,
        attributeMapping: { 'google.subject': 'assertion.sub', 'attribute.environment': 'assertion.environment' },
        attributeCondition: interpolate`assertion.repository_id == '${repoId}'`,
        oidc: { issuerUri: 'https://token.actions.githubusercontent.com' },
    });
    const federated = yield* Effect.all(
        Record.map(
            identities,
            Effect.fnUntraced(function* ({ accountId, displayName, roles }, key) {
                const environment = yield* Effect.fromOption(Record.get(environments, key), () => InfraError.of({ _tag: 'Missing' }, `${name} ${key} environment`));
                const account = new serviceaccount.Account(`${project}-${accountId}`, { project, accountId, displayName }, { dependsOn: enabled });
                return {
                    account: account.name,
                    federation: new serviceaccount.IAMMember(`${project}-${accountId}-github`, { serviceAccountId: account.name, role: 'roles/iam.workloadIdentityUser', member: interpolate`principalSet://iam.googleapis.com/${pool.name}/attribute.environment/${environment}` }).member,
                    roles: roles.map((role) => new projects.IAMMember(`${project}-${accountId}-${role}`, { project, role, member: account.member }).role),
                    variables: Record.map<string, Input<string>, Output<string>>(
                        { ...variables[key], GOOGLE_WORKLOAD_IDENTITY_PROVIDER: issuer.name, GOOGLE_SERVICE_ACCOUNT: account.email },
                        (value, variableName) => new github.ActionsEnvironmentVariable(`${name}-${key}-${variableName}`, { repository, environment, variableName, value }).value,
                    ),
                };
            }),
        ),
    );
    return {
        ...federated,
        impersonation: new serviceaccount.IAMBinding(`${project}-${identities.release.accountId}-owners`, {
            serviceAccountId: federated.release.account,
            role: 'roles/iam.serviceAccountTokenCreator',
            members: projects
                .getIamPolicyOutput({ project }, { dependsOn: enabled })
                .policyData.apply(decodePolicy)
                .apply(({ bindings = [] }) => bindings.filter(({ role }) => role === 'roles/owner').flatMap(Struct.get('members'))),
        }).members,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Federation };
