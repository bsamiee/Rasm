import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DEFAULT_WORKER_DIRECTORY_NAME } from '@cloudflare/build-output-utils';
import { workspaceRoot } from '@nx/devkit';
import { Provider, R2Bucket } from '@pulumi/cloudflare';
import { all, getOrganization, getProject, output, secret, StackReference } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { R2BucketRules } from '@rasm/web-hosting/deploy/r2-bucket-rules.node';
import { R2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Array, ByteSize, Cause, Config, ConfigProvider, Data, Effect, Option, Record, Redacted, Schema, String, Struct, UndefinedOr } from 'effect';
import { Fleet } from '#/fleet';
import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PORT = 8080;

// --- [MODELS] --------------------------------------------------------------------------

const decodeConfig = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.declare((declared): declared is App => declared instanceof App, { expected: 'App' }) }));
const decodeOrigin = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.URLFromString }));

// --- [COMPOSITION] ---------------------------------------------------------------------

class Hosting extends Data.Class<{ readonly root: string; readonly app: App }> {
    // --- [CONSTRUCTION]

    static readonly load = (file: string) =>
        Effect.tryPromise({ try: () => import(pathToFileURL(file).href), catch: (cause) => new Cause.UnknownError(cause, `${file} does not load`) }).pipe(
            Effect.flatMap(decodeConfig),
            Effect.map((config) => new Hosting({ root: dirname(file), app: config.default })),
        );

    // --- [CLOUD]

    static readonly #cloudName = (app: App, environment: keyof typeof App.environments) => `${app.resourceName(environment)}.cloudflare`;
    static readonly receiver = Effect.fnUntraced(function* (variable: string) {
        const { stdout } = yield* run(['git', 'ls-files', '-z', '--', `:(glob)**/${manifest.nx.metadata.pulumi.hosts}`], { cwd: workspaceRoot });
        const hosted = yield* Effect.forEach(stdout.split('\0').filter(String.isNonEmpty), (file) => Hosting.load(join(workspaceRoot, file)), { concurrency: 'unbounded' });
        const { path, stack } = yield* Effect.fromOption(
            Array.findFirst(hosted, ({ app }) => Option.map(Option.liftPredicate(app.env[variable], App.Binding.$is('Webhook')), ({ path: mounted }) => ({ path: mounted, stack: Hosting.#cloudName(app, 'production') }))),
            () => new Cause.NoSuchElementError(`No hosted app binds the webhook ${variable}`),
        );
        const { value } = yield* Effect.tryPromise({ try: () => new StackReference(`${getOrganization()}/${getProject()}/${stack}`).getOutputDetails('origin'), catch: (cause) => new Cause.UnknownError(cause, `${stack} has no readable origin`) }).pipe(Effect.flatMap(decodeOrigin));
        return new URL(path, value).href;
    });

    cloud(environment: keyof typeof App.environments) {
        const { app, root } = this;
        return {
            stackName: Hosting.#cloudName(app, environment),
            program: Effect.gen(function* () {
                const { deployCloudflare } = yield* Effect.promise(() => import('@rasm/web-hosting/deploy/cloudflare.node'));
                const workers = yield* deployCloudflare({ app, environment, root });
                return { ...workers, origin: output(workers[DEFAULT_WORKER_DIRECTORY_NAME]).apply((worker) => worker?.url ?? UndefinedOr.map(worker?.domains[0], (domain) => `https://${domain}`)) };
            }).pipe(
                Effect.provide(
                    ConfigProvider.layerAdd(
                        Effect.map(Fleet.read, ({ cloudflare }) => ConfigProvider.fromUnknown({ CLOUDFLARE_ACCOUNT_ID: cloudflare.accountId })),
                        { asPrimary: true },
                    ),
                ),
            ),
        };
    }

    // --- [LOCAL]

    local(zone: string) {
        return Effect.gen({ self: this }, function* () {
            const { Machine } = yield* Effect.promise(() => import('#/machine'));
            const { app, root } = this;
            const name = app.resourceName('preview');
            const program = Effect.gen(function* () {
                const { resolveConfig } = yield* Effect.promise(() => import('vite'));
                const vite = yield* Effect.tryPromise({
                    try: () =>
                        resolveConfig({ root, logLevel: 'silent' }, 'build', 'production', 'production', false, undefined, (plugins) => {
                            plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                        }),
                    catch: (cause) => new Cause.UnknownError(cause, `${app.name} Vite config does not resolve`),
                });
                const server = yield* Effect.fromOption(Record.get(vite.environments, App.bundle.environment), () => new Cause.NoSuchElementError(`${app.name} has no ${App.bundle.environment} Vite environment`));
                const { image, env, readiness, volumes, buckets } = yield* planContainer({ app, environment: 'preview', port: PORT, bundle: resolve(vite.root, server.build.outDir) });
                const machine = yield* Machine.join(zone);
                const identity = app.access === undefined ? {} : yield* Effect.orDie(Identity.encodeEnv({ _tag: 'ForwardAuth', ...Machine.forwarded, logout: `https://${Machine.guard}.${zone}/logout` }, [machine.owner]));
                const storage = yield* Array.match(Record.toEntries(buckets), {
                    onEmpty: () => Effect.succeed({ env: {}, dependsOn: [] }),
                    onNonEmpty: Effect.fnUntraced(function* (entries) {
                        const {
                            cloudflare: { accountId },
                        } = yield* Fleet.read;
                        const options = { provider: new Provider(name, { apiToken: Redacted.value(yield* Config.Redacted('CLOUDFLARE_API_TOKEN')) }) };
                        const stores = Array.map(entries, ([bucket, { protect, ...rules }]) => {
                            const store = new R2Bucket(bucket, { accountId, name: bucket, forceDestroy: !protect }, { ...options, protect });
                            return { store, configured: R2BucketRules(bucket, store, rules, options) };
                        });
                        const { endpoint, accessKeyId, secretAccessKey } = R2Credentials(name, { buckets: Array.map(stores, Struct.get('store')), access: ['Write'] }, options);
                        return { env: { AWS_ENDPOINT_URL_S3: endpoint.origin, AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: accessKeyId, AWS_SECRET_ACCESS_KEY: secretAccessKey }, dependsOn: stores.flatMap(Struct.get('configured')) };
                    }),
                });
                const { address, labels } = machine.route(name, PORT, {
                    [`traefik.http.services.${name}.loadbalancer.healthcheck.path`]: readiness.path,
                    ...(app.access === undefined ? {} : { [`traefik.http.routers.${name}.middlewares`]: Machine.guard }),
                });
                const { cpus, memory } = app.limits ?? { cpus: 1, memory: ByteSize.mebibytes(512) };
                const serving = machine.runContainer(
                    name,
                    {
                        tests: readiness.command,
                        image: machine.buildImage(name, image),
                        init: true,
                        envs: all({ ...Record.map(env, (value) => (Redacted.isRedacted(value) ? secret(Redacted.value(value)) : value)), ...storage.env, ...identity }).apply(Record.collect((variable, value) => `${variable}=${value}`)),
                        cpus: `${cpus}`,
                        memory: Math.ceil(ByteSize.toUnit(memory, 'MiB')),
                        mounts: volumes.map(({ name: volume, target, protect }) => ({ type: 'volume', source: machine.createVolume(volume, { protect }), target })),
                        labels,
                    },
                    { dependsOn: storage.dependsOn },
                );
                return { url: serving.id.apply(() => `https://${address}`) };
            });
            return { stackName: `${name}.${Machine.host(zone)}`, program };
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hosting };
