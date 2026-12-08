import { env } from 'cloudflare:workers';
import { type Array, Config, Effect, Function, Layer, Option, Predicate, Redacted, Schema, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpMiddleware, HttpRouter } from 'effect/http';
import { WebApp } from '#/app';
import { WorkersKv } from '#/cloudflare/kv';
import { Worker } from '#/cloudflare/worker';
import { HostingError } from '#/errors';
import { Renderer } from '#/html/renderer';
import { Mount } from '#/mount';

// --- [MODELS] --------------------------------------------------------------------------

const RuntimeBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    kv: Schema.declare((value): value is KVNamespace => Predicate.hasProperty(value, 'getWithMetadata') && Predicate.isFunction(value.getWithMetadata), { expected: 'KVNamespace' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = <S extends Schema.Decoder<unknown>>(schema: S, variable: string) => Schema.decodeUnknownEffect(schema)(Reflect.get(env, variable)).pipe(Effect.mapError(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Function.flow(
    Mount.make(({ app, options }) =>
        Effect.gen(function* () {
            const configured = yield* decode(Schema.NullishOr(Schema.NonEmptyString), WebApp.workerAssets.variable);
            const assets = configured === null ? undefined : yield* decode(configured === undefined ? Schema.UndefinedOr(RuntimeBinding.assets) : RuntimeBinding.assets, configured ?? WebApp.workerAssets.binding);
            return {
                runtime: {
                    sqlite: (variable: string) => Effect.all([decode(RuntimeBinding.sqlite, variable), Effect.promise(() => import('@rasm/database/dialects/sqlite/d1'))], { concurrency: 'unbounded' }).pipe(Effect.map(([db, { D1 }]) => D1.layer({ db }))),
                    bucket: (variable: string) =>
                        Effect.all(
                            [
                                Config.Literals(Struct.keys(WebApp.environments), WebApp.environmentVariable).pipe(Config.withDefault('production')),
                                decode(RuntimeBinding.bucket, variable),
                                Effect.promise(() => import('@rasm/object-storage/storage')).pipe(
                                    Effect.flatMap(({ ObjectStorage }) => ObjectStorage.awsEnvConfig),
                                    Effect.when(Config.NonEmptyString('AWS_ENDPOINT_URL_S3').pipe(Config.option, Config.map(Option.isSome))),
                                    Effect.map(Option.getOrUndefined),
                                ),
                                Effect.promise(() => import('@rasm/object-storage/r2')),
                            ],
                            { concurrency: 'unbounded' },
                        ).pipe(Effect.map(([environment, bucket, signing, { R2 }]) => R2.layer({ bucket, name: app.resourceName(environment, variable), signing }))),
                    postgres: (variable: string) => Effect.map(decode(RuntimeBinding.postgres, variable), ({ connectionString }) => Redacted.make(connectionString)),
                    kv: (variable: string) => Effect.map(decode(RuntimeBinding.kv, variable), WorkersKv.layer),
                    json: (variable: string): unknown => Reflect.get(env, variable),
                },
                services: Layer.merge(assets === undefined ? Renderer.layer({ ...options.renderer, readTemplate: (path) => HostingError.of({ _tag: 'Unavailable' }, path)() }) : Renderer.fromFetcher(assets, options.renderer), FetchHttpClient.layer),
                router: HttpRouter.middleware<{ provides: Mount }>()(
                    (effect) =>
                        Effect.provideServiceEffect(
                            effect,
                            Mount,
                            Effect.map(Worker, (execution) => ({
                                waitUntil: (task) => Effect.provideService(Worker.waitUntil(task), Worker, execution),
                                ...UndefinedOr.map(execution.cache, (cache) => ({
                                    purge: (tags: Array.NonEmptyReadonlyArray<string>) =>
                                        Effect.tryPromise({ try: () => cache.purge({ tags: [...tags] }), catch: HostingError.of({ _tag: 'Unavailable' }, 'cache.purge') }).pipe(
                                            Effect.filterOrFail(
                                                ({ success }) => success,
                                                ({ errors }) => HostingError.of({ _tag: 'Failed' }, 'cache.purge')(errors),
                                            ),
                                        ),
                                })),
                            })),
                        ),
                    { global: true },
                ),
            };
        }),
    ),
    ({ app, options, served }) => Worker.make(Worker.telemetry({ resource: { serviceName: app.name } }), { ...options.worker, fetchMiddleware: HttpMiddleware.decompression(), fetch: served }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
