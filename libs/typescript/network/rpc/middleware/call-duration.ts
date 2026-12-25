import { ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME } from '@opentelemetry/semantic-conventions';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Schema, flow } from 'effect';
import { RpcError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRpcError = Schema.is(RpcError);

const callDuration = (name: string, { maxMethods = 256, boundaries = { min: '100 micros', max: '1 minute' } }: { readonly maxMethods?: number | undefined; readonly boundaries?: OperationMetrics['boundaries'] } = {}) =>
    new OperationMetrics({ name, boundaries, attributes: { [ATTR_RPC_SYSTEM_NAME]: 'effect_rpc' }, cardinalityLimits: { [ATTR_RPC_METHOD]: maxMethods }, onFailure: flow(Cause.squash, (error) => (isRpcError(error) ? { [ATTR_RPC_STATUS_CODE]: String(error.code) } : undefined)) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { callDuration };
