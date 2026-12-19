import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Boundaries } from '@rasm/metrics/measurement/boundaries';
import { Instrument } from '@rasm/metrics/measurement/instrument';
import { Operation } from '@rasm/metrics/measurement/operation';
import { Cause, Effect, Exit, Function, Match, Record, Result, Schema, Stream } from 'effect';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface TelemetryOptions {
    readonly maxMethods?: number | undefined;
    readonly boundaries?: Boundaries | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_MAX_METHODS = 256;
const DEFAULT_DURATION_BOUNDARIES = Boundaries.logarithmic({ min: 0.0001, max: 60, precision: 0.35 });

// --- [MODELS] --------------------------------------------------------------------------

const isRpcError = Schema.is(RpcError);

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/telemetry/Telemetry') {
    static readonly server: Telemetry['Service'] = (effect, { rpc }) => defaultMetrics.server.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag });

    static makeServer(options?: TelemetryOptions): Telemetry['Service'] {
        const operation = (options === undefined ? defaultMetrics : makeMetrics(options)).server;
        return (effect, { rpc }) => operation.measure(effect, { [ATTR_RPC_METHOD]: rpc._tag });
    }

    static client<Client extends Readonly<Record<string, (...args: readonly never[]) => unknown>>>(client: Client, options?: TelemetryOptions): Client;
    static client(client: Readonly<Record<string, (...args: readonly unknown[]) => unknown>>, options?: TelemetryOptions): object {
        const operation = (options === undefined ? defaultMetrics : makeMetrics(options)).client;
        return Record.map(
            client,
            (call, method) =>
                (...args: readonly unknown[]) =>
                    Match.value(call(...args)).pipe(
                        Match.when(
                            (result: unknown): result is Effect.Effect<unknown> => Effect.isEffect(result),
                            (effect) => operation.measure(effect, { [ATTR_RPC_METHOD]: method }),
                        ),
                        Match.when(
                            (result: unknown): result is Stream.Stream<unknown> => Stream.isStream(result),
                            (stream) => operation.measureStream(stream, { [ATTR_RPC_METHOD]: method }),
                        ),
                        Match.orElse(Function.identity),
                    ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeMetrics = ({ maxMethods = DEFAULT_MAX_METHODS, boundaries = DEFAULT_DURATION_BOUNDARIES }: TelemetryOptions = {}) => {
    const RpcAttributes = Schema.Struct({ [ATTR_RPC_METHOD]: Instrument.capped(Schema.NonEmptyString, { max: maxMethods }) });
    return Record.map(
        {
            server: { name: METRIC_RPC_SERVER_CALL_DURATION, description: 'Duration of inbound RPC calls in seconds', boundaries },
            client: { name: METRIC_RPC_CLIENT_CALL_DURATION, description: 'Duration of outbound RPC calls in seconds', boundaries },
        },
        (duration) =>
            Operation.make({
                duration,
                attributes: RpcAttributes,
                fixedAttributes: { [ATTR_RPC_SYSTEM_NAME]: 'effect_rpc' },
                exitAttributes: (exit) =>
                    Exit.match(exit, {
                        onSuccess: Record.empty,
                        onFailure: (cause) =>
                            Match.value(cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined)).pipe(
                                Match.when(isRpcError, (error) => ({ [ATTR_ERROR_TYPE]: error.reason._tag, [ATTR_RPC_STATUS_CODE]: `${error.code}` })),
                                Match.orElse(() => Operation.failureAttributes(exit, { unwrapReason: true })),
                            ),
                    }),
            }),
    );
};

const defaultMetrics = makeMetrics();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
