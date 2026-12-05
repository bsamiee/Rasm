import { D1 } from '@rasm/database/d1';
import { r2Storage } from '@rasm/object-storage/r2';
import { env } from 'cloudflare:workers';
import { Config, Effect, Layer, Predicate, type Record, Redacted, Schema, Struct } from 'effect';
import { type HttpRouter, HttpServer } from 'effect/http';
import { WebApp } from '#/app';
import { mount } from '#/server/mount';
import { Worker } from '#/server/worker';

// --- [MODELS] --------------------------------------------------------------------------

const WorkerBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const readBinding = <K extends keyof typeof WorkerBinding>(kind: K, variable: string) => Effect.suspend(() => Schema.decodeUnknownEffect(WorkerBinding[kind])(Reflect.get(env, variable)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A, Err>(app: WebApp<E>, routes: Parameters<typeof mount<E, A, Err, HttpRouter.Request<'Requires', InstanceType<typeof Worker.Execution>> | HttpRouter.Request<'GlobalRequires', InstanceType<typeof Worker.Execution>>>>[2]) => {
    const runtime: Parameters<typeof mount>[1] = {
        sqlite: (variable) => Effect.map(readBinding('sqlite', variable), (db) => D1.layer({ db })),
        bucket: (variable) => Effect.zipWith(Config.Literals(Struct.keys(WebApp.modes), WebApp.bundle.mode), readBinding('bucket', variable), (mode, bucket) => r2Storage({ bucket, name: app.resource(mode, variable) })),
        postgres: (variable) => Effect.map(readBinding('postgres', variable), ({ connectionString }) => Redacted.make(connectionString)),
    };
    const application = Layer.unwrap(Effect.map(readBinding('assets', 'ASSETS'), (assets) => mount(app, runtime, routes, assets))).pipe(Layer.provide(HttpServer.layerServices));
    return Worker(Worker.telemetry({ resource: { serviceName: app.name } }), Worker.fetch(application));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
