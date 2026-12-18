import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Effect, Exit, Function, Match, Record, Result, Schema, Stream } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const ReasonError = Schema.Struct({ reason: Schema.Struct({ _tag: Schema.NonEmptyString }) });
const isRpcError = Schema.is(RpcError);
const hasReason = Schema.is(ReasonError);

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {
    static readonly server: Telemetry['Service'] = (effect, { rpc }) => metrics.server.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag });

    static client<Client extends Readonly<Record<string, (...args: readonly never[]) => unknown>>>(client: Client): Client;
    static client(client: Readonly<Record<string, (...args: readonly unknown[]) => unknown>>): object {
        return Record.map(
            client,
            (call, method) =>
                (...args: readonly unknown[]) =>
                    Match.value(call(...args)).pipe(
                        Match.when(
                            (result: unknown): result is Effect.Effect<unknown> => Effect.isEffect(result),
                            (effect) => metrics.client.measure(effect, { [ATTR_RPC_METHOD]: method }),
                        ),
                        Match.when(
                            (result: unknown): result is Stream.Stream<unknown> => Stream.isStream(result),
                            (stream) => metrics.client.measureStream(stream, { [ATTR_RPC_METHOD]: method }),
                        ),
                        Match.orElse(Function.identity),
                    ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const metrics = Record.map({ server: { name: METRIC_RPC_SERVER_CALL_DURATION, description: 'Duration of inbound RPC calls in seconds' }, client: { name: METRIC_RPC_CLIENT_CALL_DURATION, description: 'Duration of outbound RPC calls in seconds' } }, (duration) =>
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
