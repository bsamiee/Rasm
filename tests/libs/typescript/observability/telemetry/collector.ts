import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { ConfigProvider, Context, Effect, Layer, Metric, Queue, Schema, Struct } from 'effect';
import { type Headers, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const Attributes = Schema.Struct({ key: Schema.String, value: Schema.Record(Schema.String, Schema.Unknown) }).pipe(Schema.Array);
const Resource = Schema.Struct({ attributes: Attributes });
const Received = Schema.Union([
    Schema.Struct({
        resourceLogs: Schema.Struct({ resource: Resource, scopeLogs: Schema.Struct({ logRecords: Schema.Struct({ severityNumber: Schema.Int, severityText: Schema.String, body: Schema.Struct({ stringValue: Schema.optionalKey(Schema.String) }), attributes: Attributes }).pipe(Schema.Array) }).pipe(Schema.Array) }).pipe(
            Schema.Array,
        ),
    }),
    Schema.Struct({ resourceSpans: Schema.Struct({ resource: Resource, scopeSpans: Schema.Struct({ spans: Schema.Struct({ name: Schema.String }).pipe(Schema.Array) }).pipe(Schema.Array) }).pipe(Schema.Array) }),
    Schema.Struct({
        resourceMetrics: Schema.Struct({ resource: Resource, scopeMetrics: Schema.Struct({ metrics: Schema.Struct({ name: Schema.String, sum: Schema.optionalKey(Schema.Struct({ dataPoints: Schema.Struct({ asDouble: Schema.Finite }).pipe(Schema.Array) })) }).pipe(Schema.Array) }).pipe(Schema.Array) }).pipe(
            Schema.Array,
        ),
    }),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownEffect(Schema.fromJsonString(Received));

const read = (requests: readonly { readonly body: string }[]) =>
    Effect.forEach(requests, ({ body }) => decode(body)).pipe(
        Effect.map((received) => ({
            logs: received.flatMap((each) => ('resourceLogs' in each ? each.resourceLogs : [])).flatMap(({ scopeLogs }) => scopeLogs.flatMap(Struct.get('logRecords'))),
            spans: received.flatMap((each) => ('resourceSpans' in each ? each.resourceSpans : [])).flatMap(({ scopeSpans }) => scopeSpans.flatMap(Struct.get('spans'))),
            metrics: received.flatMap((each) => ('resourceMetrics' in each ? each.resourceMetrics : [])).flatMap(({ scopeMetrics }) => scopeMetrics.flatMap(Struct.get('metrics'))),
            resources: received.flatMap((each) => Object.values<readonly { readonly resource: typeof Resource.Type }[]>(each).flat()).map(({ resource }) => new Map(resource.attributes.map(({ key, value }) => [key, value]))),
        })),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const withEnvironment = (env: Readonly<Record<string, string>>) => Layer.provide([layerNodeHttp, ConfigProvider.layer(ConfigProvider.fromEnv({ env }))]);

const withOwnMetrics = Effect.provideServiceEffect(
    Metric.MetricRegistry,
    Effect.sync(() => new Map()),
);

const collector = Effect.gen(function* () {
    const server = Context.get(yield* Layer.build(layerTest), HttpServer.HttpServer);
    const requests = yield* Queue.unbounded<{ readonly path: string; readonly headers: Headers.Headers; readonly body: string }>();
    yield* HttpServer.serveEffect(
        Effect.gen(function* () {
            const { url, headers, text } = yield* HttpServerRequest.HttpServerRequest;
            yield* Queue.offer(requests, { path: url, headers, body: yield* text });
            return HttpServerResponse.empty({ status: 200 });
        }),
    ).pipe(Effect.provideService(HttpServer.HttpServer, server));
    const address = HttpServer.formatAddress(server.address);
    return { address, requests, received: Effect.flatMap(Queue.clear(requests), read), endpoint: { OTEL_EXPORTER_OTLP_ENDPOINT: address } };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { collector, withEnvironment, withOwnMetrics };
