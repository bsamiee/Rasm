import { iam, projects, serviceaccount } from '@pulumi/gcp';
import github from '@pulumi/github';
import { type Input, interpolate } from '@pulumi/pulumi';
import { type Effect, Record, Schema, Struct } from 'effect';
import type { Inventory } from '#/inventory';
import type { createRepositories } from '#/repositories';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePolicy = Schema.decodeUnknownPromise(Schema.fromJsonString(Schema.Struct({ bindings: Schema.Struct({ role: Schema.String, members: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const createWorkloadIdentityFederation = ({ key, provider, repoId, repository, environments }: Pick<Effect.Success<ReturnType<typeof createRepositories>>, 'key' | 'provider' | 'repoId' | 'repository' | 'environments'>, project: string, { publisherId }: Inventory['chromeWebStore']) => {
    const dependsOn = ['serviceusage', 'cloudresourcemanager', 'iam', 'iamcredentials', 'sts', 'chromewebstore'].map((api) => new projects.Service(`${project}-${api}`, { service: `${api}.googleapis.com`, disableOnDestroy: false }));
    const pool = new iam.WorkloadIdentityPool(`${project}-github`, { workloadIdentityPoolId: 'github', displayName: 'GitHub Actions' }, { dependsOn });
    const poolProvider = new iam.WorkloadIdentityPoolProvider(`${project}-github`, {
        workloadIdentityPoolId: pool.workloadIdentityPoolId,
        workloadIdentityPoolProviderId: 'github',
        displayName: key,
        attributeMapping: { 'google.subject': 'assertion.sub', 'attribute.environment': 'assertion.environment' },
        attributeCondition: interpolate`assertion.repository_id == '${repoId}'`,
        oidc: { issuerUri: 'https://token.actions.githubusercontent.com' },
    });
    const serviceAccounts = {
        release: { accountId: 'chrome-web-store', displayName: 'Chrome Web Store publishing', roles: [], variables: { CHROME_WEB_STORE_PUBLISHER: publisherId } },
        deploy: { accountId: 'deploy', displayName: 'Stack deploys', roles: ['roles/browser', 'roles/serviceusage.serviceUsageAdmin', 'roles/iam.workloadIdentityPoolAdmin', 'roles/iam.serviceAccountAdmin'], variables: {} },
    };
    const accounts = Record.map(serviceAccounts, ({ accountId, displayName, roles, variables }, purpose) => {
        const { environment } = environments[purpose];
        const account = new serviceaccount.Account(`${project}-${accountId}`, { accountId, displayName }, { dependsOn });
        return {
            account,
            workloadIdentityUser: new serviceaccount.IAMMember(`${project}-${accountId}-github`, { serviceAccountId: account.name, role: 'roles/iam.workloadIdentityUser', member: interpolate`principalSet://iam.googleapis.com/${pool.name}/attribute.environment/${environment}` }),
            roles: roles.map((role) => new projects.IAMMember(`${project}-${accountId}-${role}`, { project, role, member: account.member })),
            variables: Record.collect<string, Input<string>, github.ActionsEnvironmentVariable>(
                { ...variables, GOOGLE_WORKLOAD_IDENTITY_PROVIDER: poolProvider.name, GOOGLE_SERVICE_ACCOUNT: account.email },
                (variableName, value) => new github.ActionsEnvironmentVariable(`${key}-${purpose}-${variableName}`, { repository, environment, variableName, value }, { provider }),
            ),
        };
    });
    return new serviceaccount.IAMBinding(`${project}-${serviceAccounts.release.accountId}-owners`, {
        serviceAccountId: accounts.release.account.name,
        role: 'roles/iam.serviceAccountTokenCreator',
        members: projects
            .getIamPolicyOutput({ project }, { dependsOn })
            .policyData.apply(decodePolicy)
            .apply(({ bindings = [] }) => bindings.filter(({ role }) => role === 'roles/owner').flatMap(Struct.get('members'))),
    }).members;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { createWorkloadIdentityFederation };
