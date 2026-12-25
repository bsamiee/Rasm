import { basename, dirname } from 'node:path';
import { pathToFileURL } from 'node:url';
import { getOrganization, getProject, StackReference } from '@pulumi/pulumi';
import { App } from '@rasm/web-hosting/app';
import { deployCloudflare } from '@rasm/web-hosting/deploy/cloudflare.node';
import { deployDocker } from '@rasm/web-hosting/deploy/docker.node';
import { Array, Cause, Data, Effect, Record, Schema } from 'effect';
import { DockerHost } from '#/docker-host';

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
                const secrets = Record.some(app.env, App.Binding.$is('Webhook')) ? new StackReference(`${getOrganization()}/${getProject()}/${infrastructure}`).requireOutput('webhooks') : {};
                const { origin, workers } = yield* deployCloudflare({ app, environment, root, secrets });
                return { ...workers, origin };
            }),
        };
    }

    createContainerStack(engine: DockerHost['engine'], outputs: readonly string[]) {
        const { app } = this;
        const environment = 'preview';
        const name = app.resourceName(environment);
        return {
            name: `${name}.${engine.stackName}`,
            resources: Effect.gen(function* () {
                const bundle = yield* Effect.fromOption(
                    Array.findFirst(outputs, (folder) => basename(folder) === App.bundle.environment),
                    () => new Cause.NoSuchElementError(`${app.name} builds no ${App.bundle.environment} server`),
                );
                const host = yield* DockerHost.fromStackReference(engine);
                const { origin, labels } = host.route(name, app.access !== undefined && { [`traefik.http.routers.${name}.middlewares`]: DockerHost.authService });
                const container = yield* deployDocker({ app, environment, bundle, identity: host.identity, bucketScope: engine.stackName.replaceAll('.', '-'), container: { networksAdvanced: [{ name: host.network }], labels }, options: { providers: [host.provider, host.buildProvider] } });
                return { url: container.id.apply(() => origin) };
            }),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.declare((value): value is App => value instanceof App, { expected: 'App' }) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostedApp };
