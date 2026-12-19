import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Operation } from '@rasm/metrics/operation';
import { Cause, Effect, Exit, Function, Match, Record, Result, Schema, Stream } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface TelemetryOptions {
    readonly maxMethods?: number | undefined;
    readonly boundaries?: readonly number[] | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRpcError = Schema.is(RpcError);
const makeMetrics = (name: string, { maxMethods = 256, boundaries = Operation.relativeBoundaries({ min: 0.0001, max: 60, precision: 0.35 }) }: TelemetryOptions = {}) =>
    Operation.make(
        { duration: Operation.duration(name, boundaries) },
        {
            attributes: { [ATTR_RPC_SYSTEM_NAME]: 'effect_rpc' },
            labels: (method: string) => ({ [ATTR_RPC_METHOD]: method }),
            limits: { [ATTR_RPC_METHOD]: maxMethods },
            exitAttributes: Exit.match({
                onSuccess: Record.empty,
                onFailure: (cause) => {
                    const error = cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined);
                    return isRpcError(error) ? { [ATTR_ERROR_TYPE]: error.reason._tag, [ATTR_RPC_STATUS_CODE]: String(error.code) } : { [ATTR_ERROR_TYPE]: Operation.errorType(cause, { unwrapReason: true }) };
                },
            }),
        },
    );

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {
    static makeServer(options?: TelemetryOptions): Telemetry['Service'] {
        const operation = makeMetrics(METRIC_RPC_SERVER_CALL_DURATION, options);
        return (effect, { rpc }) => operation.measure(effect, rpc._tag);
    }

    static readonly server = Telemetry.makeServer();

    static client<Client extends Readonly<Record<string, (...args: readonly never[]) => unknown>>>(client: Client, options?: TelemetryOptions): Client;
    static client(client: Readonly<Record<string, (...args: readonly unknown[]) => unknown>>, options?: TelemetryOptions): object {
        const operation = makeMetrics(METRIC_RPC_CLIENT_CALL_DURATION, options);
        return Record.map(
            client,
            (call, method) =>
                (...args: readonly unknown[]) =>
                    Match.value(call(...args)).pipe(
                        Match.when(
                            (result: unknown): result is Effect.Effect<unknown> => Effect.isEffect(result),
                            (effect) => operation.measure(effect, method),
                        ),
                        Match.when(
                            (result: unknown): result is Stream.Stream<unknown> => Stream.isStream(result),
                            (stream) => operation.measureStream(stream, method),
                        ),
                        Match.orElse(Function.identity),
                    ),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
