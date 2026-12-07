import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, type Effect, Exit, Layer, Match, type Metric, Predicate, Record, Result, Schema, String } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';
import { ClientProxy } from '#/middleware/client-proxy';

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {
    static readonly server = Layer.succeed(Telemetry, (effect, { rpc }) => metrics.server.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag }));

    static readonly client = RpcMiddleware.layerClient(Telemetry, ({ rpc, request, next }) => metrics.client.measure(next(request), { [ATTR_RPC_METHOD]: rpc._tag }));

    static readonly onRequest = <X, E, R>(effect: Effect.Effect<X, E, R>, request: { readonly tag: string }): Effect.Effect<X, E, R> => metrics.server.measure(effect, { [ATTR_RPC_METHOD]: request.tag });

    static readonly wrapClient = <C extends object>(client: C): C =>
        ClientProxy(client, {
            onEffect: (method, effect) => metrics.client.measure(effect, { [ATTR_RPC_METHOD]: method }),
            onStream: (method, stream) => metrics.client.measureStream(stream, { [ATTR_RPC_METHOD]: method }),
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRpcError = Schema.is(RpcError);

const hasNonEmptyReasonTag = (value: unknown): value is { readonly reason: { readonly _tag: string } } => Predicate.hasProperty(value, 'reason') && Predicate.hasProperty(value.reason, '_tag') && Predicate.isString(value.reason._tag) && String.isNonEmpty(value.reason._tag);

const rpcExitAttributes = (exit: Exit.Exit<unknown, unknown>): Metric.Metric.AttributeSet =>
    Exit.match(exit, {
        onSuccess: Record.empty,
        onFailure: (cause) =>
            Match.value(cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined)).pipe(
                Match.when(isRpcError, (value) => ({ [ATTR_ERROR_TYPE]: value.reason._tag, [ATTR_RPC_STATUS_CODE]: `${value.code}` })),
                Match.when(hasNonEmptyReasonTag, ({ reason }) => ({ [ATTR_ERROR_TYPE]: reason._tag })),
                Match.orElse(() => OperationMetrics.failureAttributes(exit)),
            ),
    });

const metrics = Record.map(
    {
        server: { name: METRIC_RPC_SERVER_CALL_DURATION, description: 'Duration of inbound RPC calls in seconds' },
        client: { name: METRIC_RPC_CLIENT_CALL_DURATION, description: 'Duration of outbound RPC calls in seconds' },
    },
    (duration) =>
        OperationMetrics.make({
            duration: { ...duration, boundaries: [0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60] },
            attributes: { [ATTR_RPC_SYSTEM_NAME]: 'effect_rpc' },
            exitAttributes: rpcExitAttributes,
        }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
