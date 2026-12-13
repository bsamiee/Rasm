import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { all, getOrganization, getProject, secret, StackReference } from '@pulumi/pulumi';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { ByteSize, Config, ConfigProvider, Effect, Option, Record, Redacted, Schema, Struct } from 'effect';
import { InfraError } from '#/errors';
import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_LIMITS = { cpus: 1, memory: ByteSize.mebibytes(512) } as const;
const CLOUDFLARE_APPS: Record.ReadonlyRecord<string, { readonly cpus: number; readonly memory: ByteSize.ByteSize }> = {
    portfolio: { cpus: 1, memory: ByteSize.gibibytes(1) },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const hostingStack = Effect.fnUntraced(function* (project: string, released: Option.Option<{ readonly production: boolean; readonly rows: Record.ReadonlyRecord<string, string> }>) {
    const config = join(project, manifest.nx.metadata.pulumi.hosts.config);
    const app = yield* Effect.tryPromise({ try: () => import(pathToFileURL(config).href), catch: InfraError.from({ _tag: 'Unloadable' }, config) }).pipe(
        Effect.map(Struct.get('default')),
        Effect.filterOrFail(
            (declared): declared is App => declared instanceof App,
            (declared) => InfraError.of({ _tag: 'InvalidExport' }, config, declared),
        ),
    );
    const cloudflare = Record.get(CLOUDFLARE_APPS, app.name);
    if (Option.isSome(released)) {
        if (Option.isNone(cloudflare)) {
            return yield* InfraError.of({ _tag: 'Missing' }, `${app.name} Cloudflare deployment`);
        }
        const { production, rows } = released.value;
        const environment = production ? 'production' : 'preview';
        const configLayer = ConfigProvider.layerAdd(ConfigProvider.fromUnknown(rows), { asPrimary: true });
        const { deployCloudflare } = yield* Effect.tryPromise({ try: () => import('@rasm/web-hosting/deploy/cloudflare.node'), catch: InfraError.from({ _tag: 'Unloadable' }, 'Cloudflare deployment program') });
        return { stackName: `${app.resourceName(environment)}.cloudflare`, program: deployCloudflare({ app, environment, root: project }).pipe(Effect.provide(configLayer)) };
    }
    const { Machine } = yield* Effect.tryPromise({ try: () => import('#/machine'), catch: InfraError.from({ _tag: 'Unloadable' }, 'machine program') });
    const limits = Option.getOrElse(cloudflare, () => DEFAULT_LIMITS);
    const environment = 'preview';
    const { host, owner } = Machine.local;
    const name = app.resourceName(environment);
    return {
        stackName: `${name}.${host}`,
        program: Effect.gen(function* () {
            const port = 8080;
            const unloadable = InfraError.from({ _tag: 'Unloadable' }, `${app.name} Vite config`);
            const { resolveConfig } = yield* Effect.tryPromise({ try: () => import('vite'), catch: unloadable });
            const { root, environments } = yield* Effect.tryPromise({
                try: () =>
                    resolveConfig({ root: project, logLevel: 'silent' }, 'build', 'production', 'production', false, undefined, (plugins) => {
                        plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                    }),
                catch: unloadable,
            });
            const server = yield* Effect.fromOption(Record.get(environments, App.bundle.environment), () => InfraError.of({ _tag: 'Missing' }, `${app.name} ${App.bundle.environment} environment`));
            const projected = yield* planContainer({ app, environment, port, bundle: resolve(root, server.build.outDir) });
            const hub = yield* Config.option(
                Config.all({
                    DOCKERHUB_USERNAME: Config.NonEmptyString('DOCKERHUB_USERNAME'),
                    DOCKERHUB_TOKEN: Config.NonEmptyString('DOCKERHUB_TOKEN'),
                }),
            );
            const reference = new StackReference(`${getOrganization()}/${getProject()}/${host}`);
            const machine = Machine.connect({ network: reference.requireOutput('network').apply(Schema.decodeUnknownPromise(Schema.NonEmptyString)), hub: Option.getOrUndefined(hub) });
            const hasAccess = app.access !== undefined;
            const identityEnv = yield* hasAccess ? Effect.orDie(Identity.encodeEnv({ _tag: 'ForwardAuth', ...Machine.forwarded, logout: `https://${Machine.guard}.${machine.zone}/logout` }, [owner])) : Effect.succeed({});
            const { buckets } = projected;
            const storage = Record.isEmptyRecord(buckets) ? undefined : reference.requireOutput('storage').apply(Schema.decodeUnknownPromise(Machine.Storage));
            const { env, ...bucketOptions } = storage === undefined ? { env: {} } : Machine.createBuckets(name, storage, buckets);
            const { address, labels } = machine.route(name, port, {
                [`traefik.http.services.${name}.loadbalancer.healthcheck.path`]: projected.readiness.path,
                ...(hasAccess ? { [`traefik.http.routers.${name}.middlewares`]: Machine.guard } : {}),
            });
            const serving = machine.runContainer(
                name,
                {
                    tests: projected.readiness.command,
                    image: machine.buildImage(name, projected.image.dockerfile, { context: projected.image.context }),
                    init: true,
                    envs: all({
                        ...Record.map(projected.env, (value) => (Redacted.isRedacted(value) ? secret(Redacted.value(value)) : value)),
                        ...env,
                        ...identityEnv,
                    }).apply(Record.collect((variable, value) => `${variable}=${value}`)),
                    cpus: `${limits.cpus}`,
                    memory: Math.ceil(ByteSize.toUnit(limits.memory, 'MiB')),
                    mounts: projected.volumes.map(({ name: volume, target, protect }) => ({ type: 'volume', source: machine.createVolume(volume, { protect }), target })),
                    labels,
                },
                bucketOptions,
            );
            return { url: serving.id.apply(() => `https://${address}`) };
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostingStack };
