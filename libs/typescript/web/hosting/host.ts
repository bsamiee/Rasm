import type { SqlDialect } from '@rasm/database/sql-dialect';
import { ResponsePolicy } from '@rasm/http/policy/response';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { type Array, Config, Context, type Cron, type Duration, Effect, Layer, Match, Option, Predicate, Record, Ref, Schema, type Scope, Struct, UndefinedOr } from 'effect';
import type { Sharding } from 'effect/cluster';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Headers, type HttpClient, HttpEffect, HttpMiddleware, HttpRouter, type HttpServer, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import type { KeyValueStore, PersistedQueue } from 'effect/persistence';
import type { SqlClient, SqlError } from 'effect/sql';
import type { WorkflowEngine } from 'effect/workflow';
import { App } from '#/app';
import { Identity } from '#/auth/identity';
import type { RequireAllowed } from '#/auth/require-allowed';
import type { RequireSignedIn } from '#/auth/require-signed-in';
import { HostingError } from '#/errors';
import type { HtmlRenderer } from '#/html/renderer';
import { ReservedNames } from '#/reserved-names';

// --- [VALUES] --------------------------------------------------------------------------

const probePaths: ReadonlySet<string> = new Set(Record.values(App.probes));

// --- [TYPES] ---------------------------------------------------------------------------

type Access = Identity | RequireSignedIn | RequireAllowed;
type AccessServices<A> = [A] extends [undefined] ? never : Access;
type Binding = App['env'][string];
type BindingSchemas<TImages> = ReturnType<typeof bindingSchemas<TImages>>;
type NamedBinding = Binding & { readonly variable: string };
type RegisterTask = ReturnType<WebHostState['Service']['register']>;
type RequestServices = HtmlRenderer | HttpClient.HttpClient | Layer.Success<typeof webCrypto>;
type Requirements = RequestServices | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Error', unknown> | HttpRouter.Request<'GlobalError', unknown> | HttpRouter.Request.From<'Requires', RequestServices | WebHost>;
type StorageError = SqlError.SqlError | Config.ConfigError | Schema.SchemaError;

type BindingReaders<TImages> = { readonly [K in Exclude<Binding['_tag'], 'Images'>]?: (binding: Extract<NamedBinding, { readonly _tag: K }>) => Effect.Effect<BindingSchemas<TImages>[K]['Type'], Config.ConfigError | Schema.SchemaError | HostingError> } & {
    readonly Images?: (binding: Extract<NamedBinding, { readonly _tag: 'Images' }>) => Effect.Effect<TImages, HostingError>;
};

type Options<ReadinessErr = never> = {
    readonly readiness?: Effect.Effect<void, ReadinessErr>;
    readonly renderer?: Parameters<typeof HtmlRenderer.make>[1];
    readonly assetsRoot?: string;
    readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
    readonly worker?: { readonly disableLogger?: boolean; readonly passThroughOnException?: boolean; readonly flushTimeout?: Duration.Input };
};

interface BindingSchemaLambda<TImages> extends Struct.Lambda {
    (binding: Binding): BindingSchemas<TImages>[Binding['_tag']];
    readonly '~lambda.in': Binding;
    readonly '~lambda.out': BindingSchemas<TImages>[this['~lambda.in']['_tag']];
}

const JsonString = Schema.fromJsonString(Schema.Json);
const WebhookBinding = Schema.Struct({ path: Schema.TemplateLiteral(['/', Schema.String]), secret: Schema.Redacted(Schema.String) });

class WebHostState extends Context.Service<WebHostState>()('@rasm/web-hosting/host/WebHostState', {
    make: Effect.gen(function* () {
        const tasks = yield* Ref.make(Record.empty<string, Effect.Effect<void>>());
        return {
            draining: yield* Ref.make(false),
            register: (name: string) =>
                Effect.fnUntraced(function* <A, E, R>(task: Effect.Effect<A, E, R>) {
                    const services = yield* Effect.context<Exclude<R, Scope.Scope>>();
                    yield* Ref.update(tasks, Record.set(name, task.pipe(Effect.scoped, Effect.provide(services), Effect.ignore({ log: 'Error' }), Effect.annotateLogs({ 'schedule.name': name }), Effect.withSpan(`schedule ${name}`))));
                }),
            resolve: Effect.map(Ref.get(tasks), (current) => (name: string) => Effect.fromOption(Record.get(current, name), () => HostingError.of({ _tag: 'Missing' }, `schedules.${name}`))),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

class WebHost extends Context.Service<WebHost, { readonly waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.Effect<void>; readonly purge: (tags: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<void, HostingError> }>()('@rasm/web-hosting/host/WebHost') {
    static readonly runtime =
        <R, RServices, RRouter, ERouter, TImages = never>(
            runtime: (context: {
                readonly app: App;
                readonly options: Options<unknown>;
            }) => Effect.Effect<{ readonly bindings: BindingReaders<TImages>; readonly services: Layer.Layer<HtmlRenderer | HttpClient.HttpClient, never, RServices>; readonly router: Layer.Layer<HttpRouter.Request<'Requires', WebHost>, ERouter, RRouter | HttpRouter.HttpRouter> }, HostingError, R | Scope.Scope>,
        ) =>
        <const E extends App['env'], const A extends App['access'], const S extends App['schedules'], Err = never, ReadinessErr = never>(
            app: App<E, A, S>,
            routes: (bound: Schema.Struct<{ readonly [K in keyof E]: BindingSchemas<TImages>[E[K]['_tag']] }>['Type'], schedules: Record.ReadonlyRecord<keyof S & string, RegisterTask>) => Layer.Layer<never, Err, Requirements | AccessServices<A> | HttpRouter.Request.From<'Requires', AccessServices<A>>>,
            options: Options<ReadinessErr> = {},
        ) => {
            const noContent = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') });
            const serviceUnavailable = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
            const probe = (options.readiness ?? Effect.void).pipe(Effect.tapError(Effect.logWarning), Effect.match({ onFailure: () => serviceUnavailable, onSuccess: () => noContent }));
            const appLayer = Effect.gen(function* () {
                const { draining, register, resolve } = yield* WebHostState;
                const { bindings, services, router } = yield* runtime({ app, options: { ...options, renderer: { cacheControl: app.cache.document, ...(app.responses && { responses: app.responses }), ...options.renderer } } });
                const application: Layer.Layer<never, Err, Requirements | Access | HttpRouter.Request.From<'Requires', Access>> = routes(
                    yield* bindEnvironment<E, TImages>(app, bindings),
                    Record.map<keyof S & string, Cron.Cron, RegisterTask>(app.schedules, (_, name) => register(name)),
                );
                const identity = signIn(app.access);
                const requestServices = Layer.merge(services, webCrypto);
                return Layer.mergeAll(
                    HttpRouter.addAll([
                        HttpRouter.route('GET', App.probes.liveness, noContent),
                        HttpRouter.route(
                            'GET',
                            App.probes.readiness,
                            Effect.flatMap(Ref.get(draining), (closing) => (closing ? Effect.succeed(serviceUnavailable) : probe)),
                        ),
                    ]).pipe(Layer.provide(HttpRouter.disableLogger)),
                    app.responses === false ? Layer.empty : ResponsePolicy.layer(app.responses),
                    HttpRouter.middleware(HttpMiddleware.make(HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(Headers.has(response.headers, 'Cache-Control') ? response : HttpServerResponse.setHeader(response, 'Cache-Control', app.cache.api.header)))), { global: true }),
                    application.pipe(
                        HttpRouter.provideRequest(identity),
                        Layer.provideMerge(identity),
                        Layer.tap(() => Effect.flatMap(resolve, (find) => Effect.forEach(Record.keys(app.schedules), find, { discard: true }))),
                    ),
                ).pipe(Layer.provideMerge(untracedProbes), HttpRouter.provideRequest(requestServices), Layer.provide(requestServices), Layer.provide(router));
            }).pipe(Layer.unwrap);
            return { app, options, state: WebHostState.layer, appLayer };
        };

    static readonly trigger = (names: Iterable<string>) => WebHostState.use(({ resolve }) => Effect.flatMap(resolve, (find) => Effect.forEach(names, (name) => Effect.flatten(find(name)), { concurrency: 'unbounded', discard: true })));
    static readonly drain = WebHostState.use(({ draining }) => Ref.set(draining, true));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const layerOf = <A, E>() => Schema.declare((value): value is Layer.Layer<A, E> => Layer.isLayer(value));

const bindingSchemas = <TImages>() =>
    ({
        Sqlite: layerOf<SqlDialect<'writes' | 'search'> | SqlClient.SqlClient, StorageError>(),
        Postgres: Schema.Redacted(Schema.String),
        Bucket: layerOf<ObjectStorage, Config.ConfigError | Schema.SchemaError>(),
        Kv: layerOf<KeyValueStore.KeyValueStore, StorageError>(),
        Secret: Schema.Redacted(Schema.String),
        Webhook: WebhookBinding,
        Text: Schema.String,
        Json: Schema.Json,
        Queue: layerOf<PersistedQueue.PersistedQueueFactory, StorageError>(),
        Workflow: layerOf<WorkflowEngine.WorkflowEngine, StorageError>(),
        DurableObject: layerOf<Sharding.Sharding | WorkflowEngine.WorkflowEngine | PersistedQueue.PersistedQueueFactory, StorageError>(),
        Images: Schema.declare((value): value is TImages => Predicate.hasProperty(value, 'input') && Predicate.isFunction(value.input), { expected: 'ImagesBinding' }),
        RateLimit: Schema.declare((value): value is (key: string) => Effect.Effect<void, HostingError> => Predicate.isFunction(value)),
    }) as const satisfies Record<Binding['_tag'], Schema.Top>;

const bindEnvironment = <const E extends App['env'], TImages>(app: App<E>, bindings: BindingReaders<TImages>) => {
    const schemas = bindingSchemas<TImages>();
    const fields = Struct.map(
        app.env,
        Struct.lambda<BindingSchemaLambda<TImages>>((binding) => schemas[binding._tag]),
    );
    const read = Match.typeTags<NamedBinding, Effect.Effect<unknown, Config.ConfigError | Schema.SchemaError | HostingError>>()({
        ...Struct.Record(Struct.keys(schemas), ({ _tag, variable }: NamedBinding) => HostingError.of({ _tag: 'Unsupported', fields: [_tag] }, `${app.name}.${variable}`)),
        Secret: ({ variable }) => Config.Redacted(variable),
        Webhook: ({ variable, path }) => Effect.map(Config.Redacted(variable), (secret) => ({ path, secret })),
        Text: ({ variable, value }) => Config.String(variable).pipe(Config.withDefault(value)),
        Json: ({ variable, value }) => Config.schema(JsonString, variable).pipe(Config.withDefault(value)),
        ...bindings,
    });
    const readers = Record.map(app.env, (binding, variable) => read({ ...binding, variable }));
    return Effect.flatMap(Effect.all(readers, { concurrency: 'unbounded' }), Schema.decodeUnknownEffect(Schema.Struct(fields)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const signIn = (access: App['access']) =>
    UndefinedOr.match(access, {
        onUndefined: () => Effect.succeed(Layer.succeedContext(Context.makeUnsafe<Access>(new Map()))),
        onDefined: (accessOptions) =>
            Config.Boolean(ReservedNames.variables.development).pipe(
                Config.withDefault(false),
                Effect.map((development) => Identity.layer(accessOptions, { development })),
            ),
    }).pipe(Layer.unwrap);

const untracedProbes = Layer.effect(
    HttpMiddleware.TracerDisabledWhen,
    HttpMiddleware.TracerDisabledWhen.useSync((isDisabled) => (request: HttpServerRequest.HttpServerRequest) => isDisabled(request) || Option.exists(HttpServerRequest.toURL(request), ({ pathname }) => probePaths.has(pathname))),
);

const webCrypto = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto, Aead.layerWebCrypto, Cipher.layerWebCrypto, Kdf.layerWebCrypto, KeyAgreement.layerWebCrypto, KeyWrap.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebHost };
