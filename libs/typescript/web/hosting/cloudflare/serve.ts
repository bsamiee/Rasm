import { Config, type Context, Effect, Function, Layer, Option, Predicate, Redacted, Schema, Struct } from 'effect';
import { FetchHttpClient, HttpMiddleware, HttpRouter } from 'effect/http';
import { WebApp } from '#/app';
import { Worker } from '#/cloudflare/worker';
import { HostingError } from '#/errors';
import { Renderer } from '#/html/renderer';
import { mount } from '#/http/mount';

// --- [MODELS] --------------------------------------------------------------------------

const RuntimeBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    kv: Schema.declare((value): value is KVNamespace => Predicate.hasProperty(value, 'getWithMetadata') && Predicate.isFunction(value.getWithMetadata), { expected: 'KVNamespace' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Function.flow(
    mount(({ app, options }) =>
        Effect.gen(function* () {
            const env = yield* Worker.Env;
            const decode = <S extends Schema.Decoder<unknown>>(schema: S, variable: string) => Schema.decodeUnknownEffect(schema)(Reflect.get(env, variable)).pipe(Effect.mapError(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`)));
            const configured = yield* decode(Schema.NullishOr(Schema.NonEmptyString), WebApp.workerAssets.variable);
            const assets = configured === null ? undefined : yield* decode(configured === undefined ? Schema.UndefinedOr(RuntimeBinding.assets) : RuntimeBinding.assets, configured ?? WebApp.workerAssets.binding);
            return {
                runtime: {
                    sqlite: (variable: string) => Effect.all([decode(RuntimeBinding.sqlite, variable), Effect.promise(() => import('@rasm/database/d1'))], { concurrency: 'unbounded' }).pipe(Effect.map(([db, { D1 }]) => D1.layer({ db }))),
                    bucket: (variable: string) =>
                        Effect.all(
                            [
                                Config.Literals(Struct.keys(WebApp.environments), WebApp.environmentVariable).pipe(Config.withDefault('production')),
                                decode(RuntimeBinding.bucket, variable),
                                Config.option(Config.NonEmptyString('AWS_ENDPOINT_URL_S3')).pipe(
                                    Effect.flatMap(
                                        Option.match({
                                            onNone: () => Effect.undefined,
                                            onSome: () =>
                                                Effect.flatMap(
                                                    Effect.promise(() => import('@rasm/object-storage/storage')),
                                                    ({ ObjectStorage }) => ObjectStorage.awsEnvConfig,
                                                ),
                                        }),
                                    ),
                                ),
                                Effect.promise(() => import('@rasm/object-storage/r2')),
                            ],
                            { concurrency: 'unbounded' },
                        ).pipe(Effect.map(([environment, bucket, signing, { R2 }]) => R2.layer({ bucket, name: app.resourceName(environment, variable), signing }))),
                    postgres: (variable: string) => Effect.map(decode(RuntimeBinding.postgres, variable), ({ connectionString }) => Redacted.make(connectionString)),
                    kv: (variable: string) => Effect.map(decode(RuntimeBinding.kv, variable), Worker.kv),
                    json: (variable: string): unknown => Reflect.get(env, variable),
                },
                services: Layer.merge(assets === undefined ? Renderer.layer({ ...options.renderer, readTemplate: (path) => HostingError.of({ _tag: 'Unavailable' }, path)() }) : Renderer.fromFetcher(assets, options.renderer), FetchHttpClient.layer),
                router: HttpRouter.middleware<{ provides: Context.Service.Identifier<typeof mount.BackgroundTasks> }>()(
                    (effect) =>
                        Effect.provideServiceEffect(
                            effect,
                            mount.BackgroundTasks,
                            Effect.map(Worker.Execution, (execution) => ({ waitUntil: (task) => Effect.provideService(Worker.waitUntil(task), Worker.Execution, execution) })),
                        ),
                    { global: true },
                ),
            };
        }),
    ),
    ({ app, options, served }) => Worker(Worker.telemetry({ resource: { serviceName: app.name } }), { ...options.worker, fetchMiddleware: HttpMiddleware.decompression(), fetch: served }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
