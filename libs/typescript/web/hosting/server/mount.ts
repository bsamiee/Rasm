import type { Engine } from '@rasm/database/engine';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { Config, Effect, Layer, Record, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpRouter, type HttpServer } from 'effect/http';
import type { SqlClient, SqlError } from 'effect/sql';
import { WebApp } from '#/app';
import { Identity } from '#/identity';
import { Template } from '#/rendering/template';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = WebApp['env'][string];

interface Typed extends Struct.Lambda {
    (binding: Binding): (typeof Bound)[Binding['_tag']];
    readonly '~lambda.in': Binding;
    readonly '~lambda.out': (typeof Bound)[this['~lambda.in']['_tag']];
}
type Runtime = { readonly [K in 'sqlite' | 'bucket' | 'postgres']: (variable: string) => Effect.Effect<(typeof Bound)[K]['Type'], Config.ConfigError | Schema.SchemaError> };
type Served =
    | Template
    | Identity
    | SecureRandom.SecureRandom
    | Layer.Success<typeof HttpServer.layerServices>
    | HttpRouter.HttpRouter
    | HttpRouter.Request<'Requires', Template>
    | HttpRouter.Request<'Requires', Identity>
    | HttpRouter.Request<'Requires', SecureRandom.SecureRandom>
    | HttpRouter.Request<'Error', unknown>
    | HttpRouter.Request<'GlobalError', unknown>;

// --- [MODELS] --------------------------------------------------------------------------

const Bound = {
    sqlite: Schema.declare((value): value is Layer.Layer<Engine | SqlClient.SqlClient, SqlError.SqlError | Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    postgres: Schema.Redacted(Schema.String),
    bucket: Schema.declare((value): value is Layer.Layer<ObjectStorage, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    secret: Schema.Redacted(Schema.String),
    text: Schema.String,
    json: Schema.Json,
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveBinding = (runtime: Runtime, binding: Binding, variable: string) =>
    WebApp.Binding.$match(binding, {
        sqlite: () => runtime.sqlite(variable),
        bucket: () => runtime.bucket(variable),
        postgres: () => runtime.postgres(variable),
        secret: () => Config.Redacted(variable),
        text: ({ value }) => Effect.succeed(value),
        json: ({ value }) => Effect.succeed(value),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const mount = <const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, A = never, Err = never, Extra = never>(
    app: WebApp<E>,
    runtime: Runtime,
    routes: (bound: Schema.Struct<{ readonly [K in keyof E]: Struct.Apply<Typed, E[K]> }>['Type']) => Layer.Layer<A, Err, Served | Extra>,
    assets: Parameters<typeof Template.layer>[0],
) => {
    const services = Layer.mergeAll(Template.layer(assets), Identity.layer(app.allowed), SecureRandom.layerWebCrypto);
    const resolved = Record.map(app.env, (binding, variable) => resolveBinding(runtime, binding, variable));
    const typed: Schema.Decoder<Schema.Struct<{ readonly [K in keyof E]: Struct.Apply<Typed, E[K]> }>['Type']> = Schema.Struct(
        Struct.map(
            app.env,
            Struct.lambda<Typed>((binding) => Bound[binding._tag]),
        ),
    );
    return Effect.all(resolved, { concurrency: 'unbounded' }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(typed)),
        Effect.map((bound) => Layer.merge(routes(bound), Identity.routes).pipe(HttpRouter.provideRequest(services), Layer.provide(services))),
        Layer.unwrap,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
