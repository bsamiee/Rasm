import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DEFAULT_WORKER_DIRECTORY_NAME } from '@cloudflare/build-output-utils';
import { workspaceRoot } from '@nx/devkit';
import { Provider, R2Bucket } from '@pulumi/cloudflare';
import { all, output, secret } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { createR2BucketRules } from '@rasm/web-hosting/deploy/r2-bucket-rules.node';
import { createR2Credentials } from '@rasm/web-hosting/deploy/r2-credentials.node';
import { Array, ByteSize, Cause, Config, ConfigProvider, Data, Effect, Option, Record, Redacted, Schema, String, Struct, UndefinedOr } from 'effect';
import { Inventory } from '#/inventory';
import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PORT = 8080;

// --- [MODELS] --------------------------------------------------------------------------

const decodeConfig = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.declare((declared): declared is App => declared instanceof App, { expected: 'App' }) }));
const decodeManifest = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.Struct({ homepage: Schema.URLFromString }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

class Hosting extends Data.Class<{ readonly root: string; readonly app: App }> {
    // --- [CONSTRUCTION]

    static readonly load = (file: string) =>
        Effect.tryPromise({ try: () => import(pathToFileURL(file).href), catch: (cause) => new Cause.UnknownError(cause, `${file} does not load`) }).pipe(
            Effect.flatMap(decodeConfig),
            Effect.map((config) => new Hosting({ root: dirname(file), app: config.default })),
        );

    // --- [CLOUD]

    static readonly #cloudflareStackName = (app: App, environment: keyof typeof App.environments) => `${app.resourceName(environment)}.cloudflare`;
    static readonly findWebhookUrl = Effect.fnUntraced(function* (variable: string) {
        const { stdout } = yield* run(['git', 'ls-files', '-z', '--', `:(glob)**/${manifest.nx.metadata.pulumi.appConfig}`], { cwd: workspaceRoot });
        const hostings = yield* Effect.forEach(stdout.split('\0').filter(String.isNonEmpty), (file) => Hosting.load(join(workspaceRoot, file)), { concurrency: 'unbounded' });
        const { root, path } = yield* Effect.fromOption(
            Array.findFirst(hostings, ({ app, root: folder }) => Option.map(Option.liftPredicate(app.env[variable], App.Binding.$is('Webhook')), ({ path: mounted }) => ({ root: folder, path: mounted }))),
            () => new Cause.NoSuchElementError(`No hosted app binds the webhook ${variable}`),
        );
        const described = join(root, 'package.json');
        const {
            default: { homepage },
        } = yield* Effect.tryPromise({ try: () => import(pathToFileURL(described).href, { with: { type: 'json' } }), catch: (cause) => new Cause.UnknownError(cause, `${described} does not load`) }).pipe(Effect.flatMap(decodeManifest));
        return new URL(path, homepage).href;
    });

    cloudflareStack(environment: keyof typeof App.environments) {
        const { app, root } = this;
        return {
            stackName: Hosting.#cloudflareStackName(app, environment),
            program: Effect.gen(function* () {
                const { deployCloudflare } = yield* Effect.promise(() => import('@rasm/web-hosting/deploy/cloudflare.node'));
                const workers = yield* deployCloudflare({ app, environment, root });
                return { ...workers, origin: output(workers[DEFAULT_WORKER_DIRECTORY_NAME]).apply((worker) => UndefinedOr.map(worker?.domains[0], (domain) => `https://${domain}`) ?? worker?.url) };
            }).pipe(
                Effect.provide(
                    ConfigProvider.layerAdd(
                        Effect.map(Inventory.read, ({ cloudflare }) => ConfigProvider.fromUnknown({ CLOUDFLARE_ACCOUNT_ID: cloudflare.accountId })),
                        { asPrimary: true },
                    ),
                ),
            ),
        };
    }

    // --- [LOCAL]

    containerStack(domain: string) {
        return Effect.gen({ self: this }, function* () {
            const { DockerHost } = yield* Effect.promise(() => import('#/docker-host'));
            const { app, root } = this;
            const name = app.resourceName('preview');
            const program = Effect.gen(function* () {
                const { resolveConfig } = yield* Effect.promise(() => import('vite'));
                const viteConfig = yield* Effect.tryPromise({
                    try: () =>
                        resolveConfig({ root, logLevel: 'silent' }, 'build', 'production', 'production', false, undefined, (plugins) => {
                            plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                        }),
                    catch: (cause) => new Cause.UnknownError(cause, `${app.name} Vite config does not resolve`),
                });
                const nodeEnvironment = yield* Effect.fromOption(Record.get(viteConfig.environments, App.bundle.environment), () => new Cause.NoSuchElementError(`${app.name} has no ${App.bundle.environment} Vite environment`));
                const { image, env, readiness, volumes, buckets } = yield* planContainer({ app, environment: 'preview', port: PORT, bundle: resolve(viteConfig.root, nodeEnvironment.build.outDir) });
                const dockerHost = yield* DockerHost.fromStackReference(domain);
                const identityEnv = app.access === undefined ? {} : yield* Effect.orDie(Identity.encodeEnv({ _tag: 'ForwardAuth', ...DockerHost.authResponseHeaders, logout: `https://${DockerHost.authService}.${domain}/logout` }, [dockerHost.ownerEmail]));
                const storage = yield* Array.match(Record.toEntries(buckets), {
                    onEmpty: () => Effect.succeed({ env: {}, dependsOn: [] }),
                    onNonEmpty: Effect.fnUntraced(function* (entries) {
                        const {
                            cloudflare: { accountId },
                        } = yield* Inventory.read;
                        const options = { provider: new Provider(name, { apiToken: Redacted.value(yield* Config.Redacted('CLOUDFLARE_API_TOKEN')) }) };
                        const r2Buckets = Array.map(entries, ([bucketName, { protect, ...rules }]) => {
                            const bucket = new R2Bucket(bucketName, { accountId, name: bucketName, forceDestroy: !protect }, { ...options, protect });
                            return { bucket, bucketRules: createR2BucketRules(bucketName, bucket, rules, options) };
                        });
                        const { endpoint, accessKeyId, secretAccessKey } = createR2Credentials(name, { buckets: Array.map(r2Buckets, Struct.get('bucket')), access: ['Write'] }, options);
                        return { env: { AWS_ENDPOINT_URL_S3: endpoint.origin, AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: accessKeyId, AWS_SECRET_ACCESS_KEY: secretAccessKey }, dependsOn: r2Buckets.flatMap(Struct.get('bucketRules')) };
                    }),
                });
                const { hostname, labels } = dockerHost.route(name, PORT, { [`traefik.http.services.${name}.loadbalancer.healthcheck.path`]: readiness.path, ...(app.access !== undefined && { [`traefik.http.routers.${name}.middlewares`]: DockerHost.authService }) });
                const { cpus, memory } = app.limits ?? { cpus: 1, memory: ByteSize.mebibytes(512) };
                const container = dockerHost.runContainer(
                    name,
                    {
                        tests: readiness.command,
                        image: dockerHost.buildImage(name, image),
                        init: true,
                        envs: all({ ...Record.map(env, (value) => (Redacted.isRedacted(value) ? secret(Redacted.value(value)) : value)), ...storage.env, ...identityEnv }).apply(Record.collect((variable, value) => `${variable}=${value}`)),
                        cpus: `${cpus}`,
                        memory: Math.ceil(ByteSize.toUnit(memory, 'MiB')),
                        mounts: volumes.map(({ name: volume, target, protect }) => ({ type: 'volume', source: dockerHost.createVolume(volume, { protect }), target })),
                        labels,
                    },
                    { dependsOn: storage.dependsOn },
                );
                return { url: container.id.apply(() => `https://${hostname}`) };
            });
            return { stackName: `${name}.${DockerHost.stackName(domain)}`, program };
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hosting };
