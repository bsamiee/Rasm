import { ATTR_RPC_METHOD, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Layer } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { callDuration } from '#/middleware/call-duration';

// --- [TYPES] ---------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {
    static readonly layer = (options?: Parameters<typeof callDuration>[1]): Layer.Layer<Telemetry> => {
        const calls = callDuration(METRIC_RPC_SERVER_CALL_DURATION, options);
        return Layer.succeed(this, (effect, { rpc }) => calls.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag }));
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
