import { ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, flow, Layer, Schema } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';
import { mapCalls } from '#/map-calls';

// --- [TYPES] ---------------------------------------------------------------------------

class RpcMetrics extends RpcMiddleware.Service<RpcMetrics>()('@rasm/rpc/middleware/metrics/RpcMetrics') {
    static readonly layer = (options?: Pick<OperationMetrics, 'boundaries'>): Layer.Layer<RpcMetrics> => {
        const calls = callDuration(METRIC_RPC_SERVER_CALL_DURATION, options);
        return Layer.succeed(this, (effect, { rpc }) => calls.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag }));
    };

    static measure<Client extends Readonly<Record<string, (...args: readonly never[]) => unknown>>>(client: Client, options?: Pick<OperationMetrics, 'boundaries'>): Client;
    static measure<E, R>(client: Parameters<typeof mapCalls<E, R>>[0], options?: Pick<OperationMetrics, 'boundaries'>): object {
        const calls = callDuration(METRIC_RPC_CLIENT_CALL_DURATION, options);
        return mapCalls(client, (call, method) => calls.measure(call, { [ATTR_RPC_METHOD]: method }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const callDuration = (name: string, { boundaries = { min: '100 micros', max: '1 minute' } }: Pick<OperationMetrics, 'boundaries'> = {}) =>
    new OperationMetrics({ name, boundaries, attributes: { [ATTR_RPC_SYSTEM_NAME]: 'effect_rpc' }, onFailure: flow(Cause.squash, (error) => (isRpcError(error) ? { [ATTR_RPC_STATUS_CODE]: String(error.code) } : undefined)) });

const isRpcError = Schema.is(RpcError);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RpcMetrics };
