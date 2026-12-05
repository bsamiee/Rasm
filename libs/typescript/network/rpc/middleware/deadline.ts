import { Duration, Effect, Layer, Option, Result, Schema, SchemaTransformation, Stream, UndefinedOr } from 'effect';
import { Headers } from 'effect/http';
import { RpcClient, RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';
import { ClientProxy } from '#/middleware/client-proxy';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEADLINE_HEADER = 'rpc-deadline-ms';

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
                if (duration === undefined) {
                    return yield* effect;
                }
                if (Duration.isLessThanOrEqualTo(duration, Duration.zero)) {
                    return yield* RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, rpc._tag);
                }
                return Duration.isFinite(duration) ? yield* Effect.timeoutOrElse(effect, { duration, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration }, rpc._tag) }) : yield* effect;
            }),
        );
    };

    static readonly wrapClient = <C extends object>(client: C, timeout: Duration.Input): ClientProxy<C, RpcError> => {
        const configured = Duration.fromInputUnsafe(timeout);
        return ClientProxy<C, RpcError>(client, {
            stripHeader: DEADLINE_HEADER,
            onEffect: Effect.fnUntraced(function* (method, effect, headers) {
                const duration = yield* effectiveClientDeadline(headers, configured, method);
                return Option.isNone(duration)
                    ? yield* effect
                    : yield* Effect.updateService(effect, RpcClient.CurrentHeaders, Headers.set(DEADLINE_HEADER, formatDeadline(duration.value))).pipe(Effect.timeoutOrElse({ duration: duration.value, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration: duration.value }, method) }));
            }),
            onStream: (method, stream, headers) =>
                Stream.unwrap(
                    Effect.map(effectiveClientDeadline(headers, configured, method), (duration) =>
                        Option.isNone(duration)
                            ? stream
                            : stream.pipe(Stream.updateService(RpcClient.CurrentHeaders, Headers.set(DEADLINE_HEADER, formatDeadline(duration.value))), Stream.interruptWhen(Effect.sleep(duration.value).pipe(Effect.andThen(RpcError.of({ _tag: 'DeadlineExceeded', duration: duration.value }, method))))),
                    ),
                ),
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const minDuration = UndefinedOr.makeReducer(Duration.CombinerMin);
const decodeDeadlineMillis = Schema.decodeOption(Schema.String.check(Schema.isPattern(/^-?\d+$/u)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString)));

const formatDeadline = (duration: Duration.Duration) => `${Math.max(1, Math.ceil(Duration.toMillis(duration)))}`;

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

const effectiveClientDeadline = Effect.fnUntraced(function* (callHeaders: Headers.Headers | undefined, configured: Duration.Duration, subject: string) {
    const current = yield* RpcClient.CurrentHeaders;
    const currentDeadline = yield* Effect.fromResult(parseDeadlineHeader(current, subject));
    const callDeadline = callHeaders === undefined ? undefined : yield* Effect.fromResult(parseDeadlineHeader(callHeaders, subject));
    const incoming = minDuration.combine(currentDeadline, callDeadline);
    const duration = Duration.min(incoming ?? configured, configured);
    if (Duration.isLessThanOrEqualTo(duration, Duration.zero)) {
        return yield* RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject);
    }
    return Duration.isFinite(duration) ? Option.some(duration) : Option.none();
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deadline };
