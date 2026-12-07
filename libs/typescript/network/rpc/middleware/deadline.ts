import { Duration, Effect, Layer, Option, Result, Schema, SchemaTransformation, Stream, UndefinedOr } from 'effect';
import { Headers } from 'effect/http';
import { RpcClient, RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';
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
                return yield* Option.fromUndefinedOr(minDuration.combine(incoming ?? fallback, cap)).pipe(
                    Option.match({
                        onNone: () => effect,
                        onSome: (duration) => {
                            const bounded = Duration.isFinite(duration) ? Effect.timeoutOrElse(effect, { duration, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration }, rpc._tag) }) : effect;
                            return Duration.isLessThanOrEqualTo(duration, Duration.zero) ? RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, rpc._tag) : bounded;
                        },
                    }),
                );
            }),
        );
    };

    static readonly client = (timeout: Duration.Input) => {
        const configured = Duration.fromInputUnsafe(timeout);
        return RpcMiddleware.layerClient(
            Deadline,
            Effect.fnUntraced(function* ({ rpc, request, next }) {
                const duration = yield* effectiveClientDeadline(request.headers, configured, rpc._tag);
                return yield* Option.match(duration, {
                    onNone: () => next(request),
                    onSome: (bounded) => next({ ...request, headers: Headers.set(request.headers, DEADLINE_HEADER, formatDeadline(bounded)) }).pipe(Effect.timeoutOrElse({ duration: bounded, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration: bounded }, rpc._tag) })),
                });
            }),
        );
    };

    static readonly wrapClient = <C extends object>(client: C, timeout: Duration.Input): ClientProxy<C, RpcError> => {
        const configured = Duration.fromInputUnsafe(timeout);
        return ClientProxy<C, RpcError>(client, {
            stripHeader: DEADLINE_HEADER,
            onEffect: Effect.fnUntraced(function* (method, effect, headers) {
                const duration = yield* effectiveClientDeadline(headers, configured, method);
                return yield* Option.match(duration, {
                    onNone: () => effect,
                    onSome: (bounded) => Effect.updateService(effect, RpcClient.CurrentHeaders, Headers.set(DEADLINE_HEADER, formatDeadline(bounded))).pipe(Effect.timeoutOrElse({ duration: bounded, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration: bounded }, method) })),
                });
            }),
            onStream: (method, stream, headers) =>
                effectiveClientDeadline(headers, configured, method).pipe(
                    Effect.map(
                        Option.match({
                            onNone: () => stream,
                            onSome: (duration) => stream.pipe(Stream.updateService(RpcClient.CurrentHeaders, Headers.set(DEADLINE_HEADER, formatDeadline(duration))), Stream.interruptWhen(Effect.delay(RpcError.of({ _tag: 'DeadlineExceeded', duration }, method), duration))),
                        }),
                    ),
                    Stream.unwrap,
                ),
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const minDuration = UndefinedOr.makeReducer(Duration.CombinerMin);
const decodeDeadlineMillis = Schema.decodeOption(Schema.String.check(Schema.isPattern(/^-?\d+$/u)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString)));

const formatDeadline = (duration: Duration.Duration) => `${Math.max(1, Math.ceil(Duration.toMillis(duration)))}`;

const parseDeadlineHeader = (headers: Headers.Headers, subject: string): Result.Result<Duration.Duration | undefined, RpcError> =>
    Option.match(Headers.get(headers, DEADLINE_HEADER), {
        onNone: () => Result.succeed(undefined),
        onSome: (raw) =>
            Option.match(decodeDeadlineMillis(raw.trim()), {
                onNone: () => Result.fail(RpcError.of({ _tag: 'InvalidArgument', detail: `invalid ${DEADLINE_HEADER} header` }, subject)),
                onSome: (millis) => (millis <= 0 ? Result.fail(RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject)) : Result.succeed(Duration.millis(millis))),
            }),
    });

const effectiveClientDeadline = Effect.fnUntraced(function* (callHeaders: Headers.Headers | undefined, configured: Duration.Duration, subject: string) {
    const current = yield* RpcClient.CurrentHeaders;
    const currentDeadline = yield* Effect.fromResult(parseDeadlineHeader(current, subject));
    const callDeadline = callHeaders === undefined ? undefined : yield* Effect.fromResult(parseDeadlineHeader(callHeaders, subject));
    const incoming = minDuration.combine(currentDeadline, callDeadline);
    const duration = Duration.min(incoming ?? configured, configured);
    const bounded = Duration.isFinite(duration) ? Option.some(duration) : Option.none<Duration.Duration>();
    return Duration.isLessThanOrEqualTo(duration, Duration.zero) ? yield* RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject) : bounded;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deadline };
