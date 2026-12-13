import { iam, projects, serviceaccount } from '@pulumi/gcp';
import github from '@pulumi/github';
import { type Input, interpolate } from '@pulumi/pulumi';
import { Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const identities = {
    release: { accountId: 'chrome-web-store', displayName: 'Chrome Web Store publishing', roles: [] },
    deploy: { accountId: 'deploy', displayName: 'Stack deploys', roles: ['roles/browser', 'roles/serviceusage.serviceUsageAdmin', 'roles/iam.workloadIdentityPoolAdmin', 'roles/iam.serviceAccountAdmin'] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodePolicy = Schema.decodeUnknownPromise(Schema.fromJsonString(Schema.Struct({ bindings: Schema.Struct({ role: Schema.String, members: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Federation = (
    project: string,
    {
        name,
        repoId,
        repository,
        environments,
    }: {
        readonly name: string;
        readonly repoId: Input<number>;
        readonly repository: Input<string>;
        readonly environments: Readonly<Record<keyof typeof identities, { readonly environment: Input<string>; readonly variables: Record.ReadonlyRecord<string, Input<string>> }>>;
    },
) => {
    const dependsOn = ['serviceusage', 'cloudresourcemanager', 'iam', 'iamcredentials', 'sts', 'chromewebstore'].map((api) => new projects.Service(`${project}-${api}`, { project, service: `${api}.googleapis.com`, disableOnDestroy: false }));
    const pool = new iam.WorkloadIdentityPool(`${project}-github`, { project, workloadIdentityPoolId: 'github', displayName: 'GitHub Actions' }, { dependsOn });
    const issuer = new iam.WorkloadIdentityPoolProvider(`${project}-github`, {
        project,
        workloadIdentityPoolId: pool.workloadIdentityPoolId,
        workloadIdentityPoolProviderId: 'github',
        displayName: name,
        attributeMapping: { 'google.subject': 'assertion.sub', 'attribute.environment': 'assertion.environment' },
        attributeCondition: interpolate`assertion.repository_id == '${repoId}'`,
        oidc: { issuerUri: 'https://token.actions.githubusercontent.com' },
    });
    const accounts = Record.map(identities, ({ accountId, displayName, roles }, key) => {
        const { environment, variables } = environments[key];
        const account = new serviceaccount.Account(`${project}-${accountId}`, { project, accountId, displayName }, { dependsOn });
        return {
            account,
            federation: new serviceaccount.IAMMember(`${project}-${accountId}-github`, { serviceAccountId: account.name, role: 'roles/iam.workloadIdentityUser', member: interpolate`principalSet://iam.googleapis.com/${pool.name}/attribute.environment/${environment}` }),
            roles: roles.map((role) => new projects.IAMMember(`${project}-${accountId}-${role}`, { project, role, member: account.member })),
            variables: Record.map<string, Input<string>, github.ActionsEnvironmentVariable>(
                { ...variables, GOOGLE_WORKLOAD_IDENTITY_PROVIDER: issuer.name, GOOGLE_SERVICE_ACCOUNT: account.email },
                (value, variableName) => new github.ActionsEnvironmentVariable(`${name}-${key}-${variableName}`, { repository, environment, variableName, value }),
            ),
        };
    });
    return {
        ...accounts,
        impersonation: new serviceaccount.IAMBinding(`${project}-${identities.release.accountId}-owners`, {
            serviceAccountId: accounts.release.account.name,
            role: 'roles/iam.serviceAccountTokenCreator',
            members: projects
                .getIamPolicyOutput({ project }, { dependsOn })
                .policyData.apply(decodePolicy)
                .apply(({ bindings = [] }) => bindings.filter(({ role }) => role === 'roles/owner').flatMap(Struct.get('members'))),
        }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Federation };
