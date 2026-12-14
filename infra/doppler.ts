import type { SecretsSyncGithubActionsArgs } from '@pulumi/doppler';
import type { Input } from '@pulumi/pulumi';
import { Array, Cause, Effect, Schema } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';

// --- [MODELS] --------------------------------------------------------------------------

const decodeIntegrations = HttpClientResponse.schemaBodyJson(Schema.Struct({ integrations: Schema.Array(Schema.Struct({ slug: Schema.NonEmptyString, name: Schema.String, type: Schema.String })) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const connectDoppler = Effect.fnUntraced(function* ({ token, owner }: Readonly<Record<'token' | 'owner', string>>) {
    const integration = yield* HttpClientRequest.get('https://api.doppler.com/v3/integrations').pipe(
        HttpClientRequest.bearerToken(token),
        HttpClient.execute,
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap(decodeIntegrations),
        Effect.provide(FetchHttpClient.layer),
        Effect.flatMap(({ integrations }) =>
            Effect.fromOption(
                Array.findFirst(integrations, ({ type, name }) => type === 'github-actions' && name === owner),
                () => new Cause.NoSuchElementError(`Doppler GitHub integration of ${owner} is missing`),
            ),
        ),
    );
    const sdk = yield* Effect.promise(() => import('@pulumi/doppler'));
    return {
        sdk,
        createEnvironment: (projectName: string, project: Input<string>, slug: string) => new sdk.Environment(`${projectName}-${slug}`, { project, slug, name: slug }, { protect: true }).slug,
        createSecretsSync: (name: string, args: Pick<SecretsSyncGithubActionsArgs, 'project' | 'config' | 'repoName' | 'environmentName'>) =>
            new sdk.SecretsSyncGithubActions(name, { integration: integration.slug, syncTarget: 'repo', deleteBehavior: 'delete_from_target', ...args }, { aliases: [{ type: 'doppler:secretsSync/githubActions:GithubActions' }] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { connectDoppler };
