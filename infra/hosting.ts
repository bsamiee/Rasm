import { basename, dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DEFAULT_WORKER_DIRECTORY_NAME } from '@cloudflare/build-output-utils';
import { getOrganization, getProject, output, StackReference } from '@pulumi/pulumi';
import { App } from '@rasm/web-hosting/app';
import { deployCloudflare } from '@rasm/web-hosting/deploy/cloudflare.node';
import { deployDocker } from '@rasm/web-hosting/deploy/docker.node';
import { Array, Cause, Data, Effect, Option, Predicate, Record, Schema, UndefinedOr } from 'effect';
import { DockerHost } from '#/docker-host';

// --- [TYPES] ---------------------------------------------------------------------------

class Hosting extends Data.Class<{ readonly root: string; readonly app: App }> {
    static readonly load = (file: string) =>
        Effect.tryPromise({ try: () => import(pathToFileURL(file).href), catch: (cause) => new Cause.UnknownError(cause, `${file} does not load`) }).pipe(
            Effect.flatMap(decodeConfig),
            Effect.map((config) => new Hosting({ root: dirname(file), app: config.default })),
        );

    static readonly webhook = Effect.fnUntraced(function* (files: readonly string[]) {
        const hostings = yield* Effect.forEach(files, Hosting.load, { concurrency: 'unbounded' });
        const bindings = hostings.flatMap(({ app, root }) => Record.collect(Record.filter(app.env, App.Binding.$is('Webhook')), (variable, { path }) => ({ root, variable, path })));
        const [{ root, variable, path }] = yield* Effect.fromOption(
            Option.liftPredicate(bindings, (entries) => Predicate.isTupleOf(entries, 1)),
            () => new Cause.NoSuchElementError('The tailnet requires exactly one hosted webhook'),
        );
        const described = join(root, 'package.json');
        const {
            default: { name, homepage },
        } = yield* Effect.tryPromise({ try: () => import(pathToFileURL(described).href, { with: { type: 'json' } }), catch: (cause) => new Cause.UnknownError(cause, `${described} does not load`) }).pipe(Effect.flatMap(decodeManifest));
        return { name, variable, url: new URL(path, homepage).href };
    });

    cloudflareStack(environment: keyof typeof App.environments, infrastructure: string) {
        const { app, root } = this;
        return {
            name: `${app.resourceName(environment)}.cloudflare`,
            resources: Effect.gen(function* () {
                const secrets = Record.some(app.env, App.Binding.$is('Webhook')) ? new StackReference(`${getOrganization()}/${getProject()}/${infrastructure}`).requireOutput('webhooks') : {};
                const workers = yield* deployCloudflare({ app, environment, root, secrets });
                return { ...workers, origin: output(workers[DEFAULT_WORKER_DIRECTORY_NAME]).apply((worker) => UndefinedOr.map(worker?.domains[0], (domain) => `https://${domain}`) ?? worker?.url) };
            }),
        };
    }

    containerStack(site: DockerHost['site'], outputs: readonly string[]) {
        const { app } = this;
        const environment = 'preview';
        const name = app.resourceName(environment);
        return {
            name: `${name}.${site.stackName}`,
            resources: Effect.gen(function* () {
                const bundle = yield* Effect.fromOption(
                    Array.findFirst(outputs, (folder) => basename(folder) === App.bundle.environment),
                    () => new Cause.NoSuchElementError(`${app.name} builds no ${App.bundle.environment} server`),
                );
                const host = yield* DockerHost.fromStackReference(site);
                const { origin, labels } = host.route(name, app.access !== undefined && { [`traefik.http.routers.${name}.middlewares`]: DockerHost.authService });
                const container = yield* deployDocker({ app, environment, bundle, identity: host.identity, storage: site.stackName.replaceAll('.', '-'), container: { networksAdvanced: [{ name: host.network }], labels }, options: { providers: [host.provider, host.buildProvider] } });
                return { url: container.id.apply(() => origin) };
            }),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.declare((declared): declared is App => declared instanceof App, { expected: 'App' }) }));
const decodeManifest = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.Struct({ name: Schema.NonEmptyString, homepage: Schema.URLFromString }) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hosting };
