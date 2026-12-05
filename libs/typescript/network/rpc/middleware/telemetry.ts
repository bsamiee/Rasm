import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Exit, Layer, Option, Predicate, type Record, Schema } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';
import { wrapRpcClient } from '#/middleware/client-proxy';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RPC_SYSTEM = 'effect_rpc';
const DURATION_BUCKETS = [0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 7.5, 10, 30, 60] as const;

// --- [MODELS] --------------------------------------------------------------------------

const isRpcError = Schema.is(RpcError);

// --- [OPERATIONS] ----------------------------------------------------------------------

const rpcExitAttributes = (exit: Exit.Exit<unknown, unknown>): Record.ReadonlyRecord<string, string> => {
    if (Exit.isSuccess(exit)) {
        return {};
    }
    if (Cause.hasInterruptsOnly(exit.cause)) {
        return OperationMetrics.failureAttributes(exit);
    }
    const value = exit.cause.pipe(
        Cause.findErrorOption,
        Option.orElse(() => Option.getSuccess(Cause.findDefect(exit.cause))),
        Option.getOrUndefined,
    );
    if (isRpcError(value)) {
        return { [ATTR_ERROR_TYPE]: value.reason._tag, [ATTR_RPC_STATUS_CODE]: `${value.code}` };
    }
    if (Predicate.hasProperty(value, 'reason') && Predicate.hasProperty(value.reason, '_tag') && Predicate.isString(value.reason._tag)) {
        return { [ATTR_ERROR_TYPE]: value.reason._tag };
    }
    return OperationMetrics.failureAttributes(exit);
};

const serverMetrics = OperationMetrics.make({
    duration: { name: METRIC_RPC_SERVER_CALL_DURATION, description: 'Duration of inbound RPC calls in seconds', boundaries: DURATION_BUCKETS },
    attributes: { [ATTR_RPC_SYSTEM_NAME]: RPC_SYSTEM },
    exitAttributes: rpcExitAttributes,
});

const clientMetrics = OperationMetrics.make({
    duration: { name: METRIC_RPC_CLIENT_CALL_DURATION, description: 'Duration of outbound RPC calls in seconds', boundaries: DURATION_BUCKETS },
    attributes: { [ATTR_RPC_SYSTEM_NAME]: RPC_SYSTEM },
    exitAttributes: rpcExitAttributes,
});

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {
    static readonly server = Layer.succeed(Telemetry, (effect, { rpc }) => serverMetrics.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag }));

    static readonly wrapClient = <C extends object>(client: C): C =>
        wrapRpcClient(client, {
            onEffect: (method, effect) => clientMetrics.measure(effect, { [ATTR_RPC_METHOD]: method }),
            onStream: (method, stream) => clientMetrics.measureStream(stream, { [ATTR_RPC_METHOD]: method }),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
