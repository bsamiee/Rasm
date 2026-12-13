import { type Client, SchemaRegistryClient } from '@confluentinc/schemaregistry';
import { Config, Context, Duration, Effect, Layer, Schema, SchemaGetter } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpServerResponse } from 'effect/http';
import { SchemaRegistryError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Secret = Schema.RedactedFromValue(Schema.String);
const Bearer = { logicalCluster: Schema.String, identityPoolId: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String).pipe(Schema.mutable)])) };
const AzureImds = Schema.Literal('OAUTHBEARER_AZURE_IMDS');

class RegistryConfig extends Schema.Opaque<RegistryConfig>()(
    Schema.Struct({
        baseURLs: Schema.NonEmptyArray(Schema.String).pipe(Schema.mutable),
        cacheCapacity: Schema.optionalKey(Schema.Int),
        cacheLatestTtl: Schema.optionalKey(Schema.Finite.pipe(Schema.decodeTo(Schema.Duration, { decode: SchemaGetter.transform(Duration.seconds), encode: SchemaGetter.transform(Duration.toSeconds) }))),
        isForward: Schema.optionalKey(Schema.Boolean),
        basicAuthCredentials: Schema.optionalKey(
            Schema.Union([
                Schema.Struct({ credentialsSource: Schema.Literals(['USER_INFO', 'URL']), userInfo: Secret }),
                Schema.Struct({ credentialsSource: Schema.Literal('SASL_INHERIT'), sasl: Schema.Struct({ mechanism: Schema.optionalKey(Schema.Literals(['PLAIN', 'SCRAM-SHA-256', 'SCRAM-SHA-512'])), username: Schema.String, password: Secret }) }),
            ]),
        ),
        bearerAuthCredentials: Schema.optionalKey(
            Schema.Union([
                Schema.Struct({ ...Bearer, credentialsSource: Schema.Literal('STATIC_TOKEN'), token: Secret }),
                Schema.Struct({ ...Bearer, credentialsSource: Schema.Literal('OAUTHBEARER'), issuerEndpointUrl: Schema.String, clientId: Schema.String, clientSecret: Secret, scope: Schema.String }),
                Schema.Struct({ ...Bearer, credentialsSource: AzureImds, issuerEndpointUrl: Schema.String, issuerEndpointQuery: Schema.optionalKey(Schema.String) }),
                Schema.Struct({ ...Bearer, credentialsSource: AzureImds, issuerEndpointQuery: Schema.String }),
            ]),
        ),
        maxRetries: Schema.optionalKey(Schema.Int),
        retriesWait: Schema.optionalKey(Schema.DurationFromMillis),
        retriesMaxWait: Schema.optionalKey(Schema.DurationFromMillis),
    }).pipe(Schema.encodeKeys({ cacheLatestTtl: 'cacheLatestTtlSecs', retriesWait: 'retriesWaitMs', retriesMaxWait: 'retriesMaxWaitMs' })),
) {}

const encodeConfig = Schema.encodeEffect(RegistryConfig);

// --- [SERVICES] ------------------------------------------------------------------------

class SchemaRegistry extends Context.Service<SchemaRegistry>()('@rasm/schema-registry/client/SchemaRegistry', {
    make: Effect.fnUntraced(function* (config: RegistryConfig) {
        const context = yield* Effect.context<never>();
        const http = yield* HttpClient.HttpClient;
        const configuration = SchemaRegistryError.from({ _tag: 'Configuration' }, config.baseURLs[0]);
        const encoded = yield* Effect.mapError(encodeConfig(config), configuration);
        const client = yield* Effect.acquireRelease(
            Effect.try({
                try: () =>
                    SchemaRegistryClient.newClient({
                        ...encoded,
                        createAxiosDefaults: {
                            adapter: 'fetch',
                            env: {
                                fetch: (input, init) => {
                                    const request = new Request(input, init);
                                    return Effect.runPromiseWith(context)(
                                        Effect.promise(() => request.bytes()).pipe(
                                            Effect.flatMap((body) => http.execute(HttpClientRequest.setBody(HttpClientRequest.fromWeb(request), body.byteLength === 0 ? HttpBody.empty : HttpBody.uint8Array(body, request.headers.get('content-type') ?? undefined)))),
                                            Effect.map((response) => HttpServerResponse.toWeb(HttpServerResponse.fromClientResponse(response), { context, signal: request.signal })),
                                            Effect.catch((error) => Effect.die(new TypeError('fetch failed', { cause: error }))),
                                        ),
                                        { signal: request.signal },
                                    );
                                },
                            },
                        },
                    }),
                catch: configuration,
            }),
            (opened) => Effect.promise(() => Promise.resolve(opened.close())),
        );
        return {
            client,
            call: <A>(subject: string, run: (client: Client) => Promise<A>) => Effect.tryPromise({ try: () => run(client), catch: SchemaRegistryError.fromForeign(subject) }),
        };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerSchemaRegistry = (config: RegistryConfig) => Layer.effect(SchemaRegistry, SchemaRegistry.make(config));
const layerSchemaRegistryConfig = (config: Config.Wrap<RegistryConfig>) => Layer.effect(SchemaRegistry, Config.unwrap(config).pipe(Effect.flatMap(SchemaRegistry.make)));
const layerMockSchemaRegistry = layerSchemaRegistry({ baseURLs: ['mock://'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { layerMockSchemaRegistry, layerSchemaRegistry, layerSchemaRegistryConfig, SchemaRegistry };
