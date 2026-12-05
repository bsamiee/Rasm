import { Duration, Effect, Layer, Option, Result, Schema, SchemaTransformation, Stream, UndefinedOr } from 'effect';
import { Headers } from 'effect/http';
import { RpcClient, RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';
import { wrapRpcClient } from '#/middleware/client-proxy';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEADLINE_HEADER = 'rpc-deadline-ms';

// --- [MODELS] --------------------------------------------------------------------------

const minDuration = UndefinedOr.makeReducer(Duration.CombinerMin);
const decodeDeadlineMillis = Schema.decodeOption(Schema.String.check(Schema.isPattern(/^-?\d+$/u)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString)));

// --- [SERVICES] ------------------------------------------------------------------------

class Deadline extends RpcMiddleware.Service<Deadline>()('@rasm/rpc/middleware/deadline/Deadline', { error: RpcError }) {
    static readonly server = (options?: { readonly default?: Duration.Input | undefined; readonly max?: Duration.Input | undefined }) => {
        const fallback = UndefinedOr.map(options?.default, Duration.fromInputUnsafe);
        const cap = UndefinedOr.map(options?.max, Duration.fromInputUnsafe);
        return Layer.succeed(
            Deadline,
            Effect.fnUntraced(function* (effect, { headers, rpc }) {
                const incoming = yield* Effect.fromResult(parseDeadlineHeader(headers, rpc._tag));
                const duration = minDuration.combine(incoming ?? fallback, cap);
                return duration !== undefined && Duration.isFinite(duration) ? yield* enforceTimeout(effect, duration, rpc._tag) : yield* effect;
            }),
        );
    };

    static readonly wrapClient = <C extends object>(client: C, timeout: Duration.Input): wrapRpcClient.Wrapped<C, RpcError> => {
        const configured = Duration.fromInputUnsafe(timeout);
        return wrapRpcClient<C, RpcError>(client, {
            stripHeader: DEADLINE_HEADER,
            onEffect: Effect.fnUntraced(function* (method, effect, headers) {
                const active = yield* effectiveClientDeadline(headers, configured, method);
                return active === null ? yield* effect : yield* enforceTimeout(RpcClient.withHeaders(effect, stampHeader(active.duration)), active.duration, method);
            }),
            onStream: (method, stream, headers) =>
                Stream.unwrap(
                    Effect.map(effectiveClientDeadline(headers, configured, method), (active) =>
                        active === null
                            ? stream
                            : stream.pipe(
                                  Stream.provideService(RpcClient.CurrentHeaders, Headers.merge(active.current, active.duration.pipe(stampHeader, Headers.fromInput))),
                                  Stream.interruptWhen(Effect.sleep(active.duration).pipe(Effect.andThen(() => RpcError.of({ _tag: 'DeadlineExceeded', duration: active.duration }, method)))),
                              ),
                    ),
                ),
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseDeadlineHeader = (headers: Headers.Headers, subject: string): Result.Result<Duration.Duration | undefined, RpcError> => {
    const raw = Option.getOrUndefined(Headers.get(headers, DEADLINE_HEADER));
    if (raw === undefined) {
        return Result.succeed(undefined);
    }
    const millis = Option.getOrUndefined(decodeDeadlineMillis(raw.trim()));
    if (millis === undefined) {
        return Result.fail(RpcError.of({ _tag: 'InvalidArgument', detail: `invalid ${DEADLINE_HEADER} header` }, subject));
    }
    return millis <= 0 ? Result.fail(RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject)) : Result.succeed(Duration.millis(millis));
};

const enforceTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>, duration: Duration.Duration, subject: string): Effect.Effect<A, E | RpcError, R> =>
    Duration.isLessThanOrEqualTo(duration, Duration.zero) ? RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject) : Effect.timeoutOrElse(effect, { duration, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject) });

const effectiveClientDeadline = Effect.fnUntraced(function* (callHeaders: Headers.Headers | undefined, configured: Duration.Duration, subject: string) {
    const current = yield* RpcClient.CurrentHeaders;
    const currentDeadline = yield* Effect.fromResult(parseDeadlineHeader(current, subject));
    const callDeadline = callHeaders === undefined ? undefined : yield* Effect.fromResult(parseDeadlineHeader(callHeaders, subject));
    const incoming = minDuration.combine(currentDeadline, callDeadline);
    const duration = incoming === undefined ? configured : Duration.min(incoming, configured);
    if (!Duration.isFinite(duration)) {
        return null;
    }
    if (Duration.isLessThanOrEqualTo(duration, Duration.zero)) {
        return yield* RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject);
    }
    return { current, duration };
});

const stampHeader = (duration: Duration.Duration) => ({ [DEADLINE_HEADER]: `${Math.max(1, Math.ceil(Duration.toMillis(duration)))}` });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deadline };
