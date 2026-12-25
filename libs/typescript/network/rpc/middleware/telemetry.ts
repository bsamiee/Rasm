import { ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Operation } from '@rasm/telemetry/metrics/operation';
import { Effect, Predicate, Record, Schema, Stream } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface TelemetryOptions {
    readonly maxMethods?: number | undefined;
    readonly boundaries?: Parameters<typeof Operation.duration>[1] | undefined;
}

const isRpcError = Schema.is(RpcError);
const makeMetrics = (name: string, { maxMethods = 256, boundaries = { min: '100 micros', max: '1 minute' } }: TelemetryOptions = {}) =>
    Operation.make({ duration: Operation.duration(name, boundaries) }, { attributes: { [ATTR_RPC_SYSTEM_NAME]: 'effect_rpc' }, limits: { [ATTR_RPC_METHOD]: maxMethods }, onFailure: (error) => (isRpcError(error) ? { [ATTR_RPC_STATUS_CODE]: String(error.code) } : undefined) });

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {
    static makeServer(options?: TelemetryOptions): Telemetry['Service'] {
        const operation = makeMetrics(METRIC_RPC_SERVER_CALL_DURATION, options);
        return (effect, { rpc }) => operation.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag });
    }

    static readonly server = Telemetry.makeServer();

    static client<Client extends Readonly<Record<string, (...args: readonly never[]) => unknown>>>(client: Client, options?: TelemetryOptions): Client;
    static client(client: Readonly<Record<string, unknown>>, options?: TelemetryOptions): object {
        const operation = makeMetrics(METRIC_RPC_CLIENT_CALL_DURATION, options);
        return Record.map(client, (call, method) =>
            Predicate.isFunction(call)
                ? (...args: readonly unknown[]) => {
                      const result: unknown = Reflect.apply(call, client, args);
                      return Effect.isEffect(result) || Stream.isStream(result) ? operation.measure(result, { [ATTR_RPC_METHOD]: method }) : result;
                  }
                : call,
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
