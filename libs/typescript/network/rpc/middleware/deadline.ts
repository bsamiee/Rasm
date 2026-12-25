import { Duration, Effect, Function, Layer, Option, Schema, SchemaTransformation } from 'effect';
import { Headers } from 'effect/http';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const HEADER = 'rpc-timeout-ms';

// --- [TYPES] ---------------------------------------------------------------------------

class Deadline extends RpcMiddleware.Service<Deadline>()('@rasm/rpc/middleware/deadline', { error: RpcError.JsonRpc }) {
    static readonly layer = ({ default: fallback = Duration.infinity, max = Duration.infinity }: { readonly default?: Duration.Input | undefined; readonly max?: Duration.Input | undefined } = {}): Layer.Layer<Deadline> => {
        const runWithTimeout = enforce(Duration.fromInputUnsafe(fallback), Duration.fromInputUnsafe(max));
        return Layer.succeed(this, (effect, { headers, rpc }) => runWithTimeout(headers, rpc._tag, () => effect));
    };

    static readonly layerClient = (timeout: Duration.Input): Layer.Layer<RpcMiddleware.ForClient<Deadline>> => {
        const runWithTimeout = enforce(Duration.fromInputUnsafe(timeout));
        return RpcMiddleware.layerClient(this, ({ rpc, request, next }) =>
            runWithTimeout(request.headers, rpc._tag, (duration) => next(Duration.isFinite(duration) ? { ...request, headers: Headers.set(request.headers, HEADER, `${Math.ceil(Duration.toMillis(duration))}`) } : request).pipe(request.discard === true ? Function.identity : Effect.andThen(Effect.never))),
        );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDeadline = Schema.decodeUnknownOption(Schema.Trim.check(Schema.isPattern(/^-?\d+$/v)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString), Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis)));

const enforce =
    (fallback: Duration.Duration, cap = fallback) =>
    <A, E, R>(headers: Headers.Headers, subject: string, run: (duration: Duration.Duration) => Effect.Effect<A, E, R>) =>
        Option.match(Headers.get(headers, HEADER), { onNone: () => Effect.succeed(fallback), onSome: (raw) => Effect.fromOption(decodeDeadline(raw), () => RpcError.of({ _tag: 'InvalidArgument', detail: `invalid ${HEADER} header` }, subject)) }).pipe(
            Effect.map((duration) => Duration.min(duration, cap)),
            Effect.filterOrFail(Duration.isGreaterThan(Duration.zero), () => RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject)),
            Effect.flatMap((duration) => Effect.timeoutOrElse(run(duration), { duration, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject) })),
        );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deadline };
