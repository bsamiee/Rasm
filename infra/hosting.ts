import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DEFAULT_WORKER_DIRECTORY_NAME } from '@cloudflare/build-output-utils';
import { workspaceRoot } from '@nx/devkit';
import { all, getOrganization, getProject, output, secret, StackReference } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { Array, ByteSize, Config, ConfigProvider, Data, Effect, Function, Option, Record, Redacted, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { InfraError } from '#/errors';
import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_LIMITS = { cpus: 1, memory: ByteSize.mebibytes(512) } as const;
const PORT = 8080;

// --- [MODELS] --------------------------------------------------------------------------

const Hub = Schema.Struct(Struct.Record(['DOCKERHUB_USERNAME', 'DOCKERHUB_TOKEN'], Schema.NonEmptyString)).pipe(Config.schema, Config.option);
const readSender = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([Schema.NonEmptyString, '_WEBHOOK_SECRET']));

// --- [COMPOSITION] ---------------------------------------------------------------------

class Hosting extends Data.Class<{ readonly config: string; readonly app: App }> {
    // --- [CONSTRUCTION]

    static readonly load = Effect.fnUntraced(function* (config: string) {
        const app = yield* Effect.tryPromise({ try: () => import(pathToFileURL(config).href), catch: InfraError.from({ _tag: 'Unloadable' }, config) }).pipe(
            Effect.map(Struct.get('default')),
            Effect.filterOrFail(
                (declared): declared is App => declared instanceof App,
                (declared) => InfraError.of({ _tag: 'InvalidExport' }, config, declared),
            ),
        );
        return new Hosting({ config, app });
    });
    static readonly binding = Effect.fnUntraced(function* (variable: string) {
        const { stdout } = yield* run(['git', 'ls-files', '-z', '--', `:(glob)**/${manifest.nx.metadata.pulumi.hosts}`], { cwd: workspaceRoot });
        const hosted = yield* Effect.forEach(stdout.split('\0').filter(String.isNonEmpty), (file) => Hosting.load(join(workspaceRoot, file)), { concurrency: 'unbounded' });
        return yield* Effect.fromOption(
            Array.findFirst(hosted, ({ app }) => App.Binding.$is('Secret')(app.env[variable])),
            () => InfraError.of({ _tag: 'Missing' }, `${variable} binding`),
        );
    });

    // --- [STACKS]

    cloudStack(environment: keyof typeof App.environments) {
        return `${this.app.resourceName(environment)}.cloudflare`;
    }

    cloud(environment: keyof typeof App.environments) {
        const { app, config } = this;
        return Effect.gen(function* () {
            const { deployCloudflare } = yield* Effect.tryPromise({ try: () => import('@rasm/web-hosting/deploy/cloudflare.node'), catch: InfraError.from({ _tag: 'Unloadable' }, 'Cloudflare deployment program') });
            const workers = yield* deployCloudflare({ app, environment, root: dirname(config) });
            const origin = output(workers[DEFAULT_WORKER_DIRECTORY_NAME]).apply((worker) => worker?.url ?? UndefinedOr.map(worker?.domains[0], (domain) => `https://${domain}`));
            const senders = Record.filterMap(Record.filter(app.env, App.Binding.$is('Secret')), (_, variable) => Result.fromOption(readSender(variable), Function.constVoid));
            return { ...workers, receivers: origin.apply((base) => (base === undefined ? {} : Record.map(senders, ([sender]) => new URL(sender.toLowerCase(), base).href))) };
        });
    }

    local(environment: keyof typeof App.environments) {
        const { app, config } = this;
        const name = app.resourceName(environment);
        return Effect.gen(function* () {
            const { Machine } = yield* Effect.tryPromise({ try: () => import('#/machine'), catch: InfraError.from({ _tag: 'Unloadable' }, 'machine program') });
            const site = yield* Machine.local;
            const program = Effect.gen(function* () {
                const unloadable = InfraError.from({ _tag: 'Unloadable' }, `${app.name} Vite config`);
                const { resolveConfig } = yield* Effect.tryPromise({ try: () => import('vite'), catch: unloadable });
                const { root, environments } = yield* Effect.tryPromise({
                    try: () =>
                        resolveConfig({ root: dirname(config), logLevel: 'silent' }, 'build', 'production', 'production', false, undefined, (plugins) => {
                            plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                        }),
                    catch: unloadable,
                });
                const server = yield* Effect.fromOption(Record.get(environments, App.bundle.environment), () => InfraError.of({ _tag: 'Missing' }, `${app.name} ${App.bundle.environment} environment`));
                const projected = yield* planContainer({ app, environment, port: PORT, bundle: resolve(root, server.build.outDir) });
                const hub = yield* Hub;
                const reference = new StackReference(`${getOrganization()}/${getProject()}/${site.host}`);
                const machine = Machine.connect(site, { network: reference.requireOutput('network').apply(Schema.decodeUnknownPromise(Schema.NonEmptyString)), hub: Option.getOrUndefined(hub) });
                const hasAccess = app.access !== undefined;
                const identityEnv = yield* hasAccess ? Effect.orDie(Identity.encodeEnv({ _tag: 'ForwardAuth', ...Machine.forwarded, logout: `https://${Machine.guard}.${site.zone}/logout` }, [site.owner])) : Effect.succeed({});
                const { env, ...bucketOptions } = yield* Machine.createBuckets(name, projected.buckets);
                const { address, labels } = machine.route(name, PORT, {
                    [`traefik.http.services.${name}.loadbalancer.healthcheck.path`]: projected.readiness.path,
                    ...(hasAccess ? { [`traefik.http.routers.${name}.middlewares`]: Machine.guard } : {}),
                });
                const { cpus, memory } = app.limits ?? DEFAULT_LIMITS;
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
                        cpus: `${cpus}`,
                        memory: Math.ceil(ByteSize.toUnit(memory, 'MiB')),
                        mounts: projected.volumes.map(({ name: volume, target, protect }) => ({ type: 'volume', source: machine.createVolume(volume, { protect }), target })),
                        labels,
                    },
                    bucketOptions,
                );
                return { url: serving.id.apply(() => `https://${address}`) };
            });
            return { stackName: `${name}.${site.host}`, program };
        });
    }

    plan(published: Option.Option<boolean>, rows: Record.ReadonlyRecord<string, string>) {
        const provided = Effect.provide(ConfigProvider.layerAdd(ConfigProvider.fromUnknown(rows), { asPrimary: true }));
        return Option.match(published, {
            onNone: () => Effect.map(this.local('preview'), ({ stackName, program }) => ({ stackName, program: provided(program) })),
            onSome: (released) => {
                const environment = released ? 'production' : 'preview';
                return Effect.succeed({ stackName: this.cloudStack(environment), program: provided(this.cloud(environment)) });
            },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hosting };
