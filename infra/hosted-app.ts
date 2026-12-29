import { dirname } from 'node:path';
import { pathToFileURL } from 'node:url';
import { automation, getOrganization, getProject, StackReference } from '@pulumi/pulumi';
import { App } from '@rasm/web-hosting/app';
import { deployCloudflare } from '@rasm/web-hosting/deploy/cloudflare.node';
import { Cause, Data, Effect, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class HostedApp extends Data.Class<{ readonly root: string; readonly app: App }> {
    static readonly load = (file: string) =>
        Effect.tryPromise({ try: () => import(pathToFileURL(file).href), catch: (cause) => new Cause.UnknownError(cause, `${file} does not load`) }).pipe(
            Effect.flatMap(decodeConfig),
            Effect.map((config) => new HostedApp({ root: dirname(file), app: config.default })),
        );

    static readonly readWebhooks = Effect.fnUntraced(function* (files: readonly string[]) {
        const apps = yield* Effect.forEach(files, HostedApp.load, { concurrency: 'unbounded' });
        return yield* Effect.all(Record.fromEntries(apps.flatMap(({ app }) => Record.collect(app.webhookUrls, (variable, url) => [variable, Effect.fromOption(url, () => new Cause.NoSuchElementError(`${app.name} declares no domain for ${variable}`))] as const))));
    });

    createCloudflareStack(environment: keyof typeof App.environments, infrastructure: string) {
        const { app, root } = this;
        return {
            name: `${app.resourceName(environment)}.cloudflare`,
            resources: Effect.gen(function* () {
                const secrets = Record.some(app.env, App.Binding.$is('Webhook')) ? new StackReference(automation.fullyQualifiedStackName(getOrganization(), getProject(), infrastructure)).requireOutput('webhooks') : {};
                const { origin, workers } = yield* deployCloudflare({ app, environment, root, secrets });
                return { ...workers, origin };
            }),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.declare((value): value is App => value instanceof App, { expected: 'App' }) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostedApp };
