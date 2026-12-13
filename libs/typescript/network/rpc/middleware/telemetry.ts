import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Exit, Layer, Match, Record, Result, Schema } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const ReasonError = Schema.Struct({ reason: Schema.Struct({ _tag: Schema.NonEmptyString }) });
const isRpcError = Schema.is(RpcError);
const hasReason = Schema.is(ReasonError);

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const metrics = Record.map(
    {
        server: { name: METRIC_RPC_SERVER_CALL_DURATION, description: 'Duration of inbound RPC calls in seconds' },
        client: { name: METRIC_RPC_CLIENT_CALL_DURATION, description: 'Duration of outbound RPC calls in seconds' },
    },
    (duration) =>
        OperationMetrics.make({
            duration,
            attributes: { [ATTR_RPC_SYSTEM_NAME]: 'effect_rpc' },
            exitAttributes: (exit) =>
                Exit.match(exit, {
                    onSuccess: Record.empty,
                    onFailure: (cause) =>
                        Match.value(cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined)).pipe(
                            Match.when(isRpcError, (error) => ({ [ATTR_ERROR_TYPE]: error.reason._tag, [ATTR_RPC_STATUS_CODE]: `${error.code}` })),
                            Match.when(hasReason, ({ reason }) => ({ [ATTR_ERROR_TYPE]: reason._tag })),
                            Match.orElse(() => OperationMetrics.failureAttributes(exit)),
                        ),
                }),
        }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerTelemetry = Layer.succeed(Telemetry, (effect, { rpc }) => metrics.server.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag }));
const layerTelemetryClient = RpcMiddleware.layerClient(Telemetry, ({ rpc, request, next }) => metrics.client.measure(next(request), { [ATTR_RPC_METHOD]: rpc._tag }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { layerTelemetry, layerTelemetryClient, Telemetry };
