import { Duration, Effect, Layer, Option, Schema, SchemaTransformation } from 'effect';
import { Headers } from 'effect/http';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEADER = 'rpc-deadline-ms';
const MILLIS = Schema.decodeUnknownOption(Schema.String.check(Schema.isPattern(/^-?\d+$/u)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString)));

// --- [SERVICES] ------------------------------------------------------------------------

class Deadline extends RpcMiddleware.Service<Deadline>()('@rasm/rpc/middleware/deadline/Deadline', { error: RpcError }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const limit = (headers: Headers.Headers, { fallback, cap }: { readonly fallback: Duration.Duration; readonly cap: Duration.Duration }, subject: string): Effect.Effect<Duration.Duration, RpcError> =>
    Option.match(Headers.get(headers, HEADER), {
        onNone: () => Effect.succeed(fallback),
        onSome: (raw) => Effect.fromOption(Option.map(MILLIS(raw.trim()), Duration.millis), () => RpcError.of({ _tag: 'InvalidArgument', detail: `invalid ${HEADER} header` }, subject)),
    }).pipe(
        Effect.map((duration) => Duration.min(duration, cap)),
        Effect.filterOrFail(Duration.isGreaterThan(Duration.zero), () => RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject)),
    );

const bound = <A, E, R>(effect: Effect.Effect<A, E, R>, duration: Duration.Duration, subject: string) => Effect.timeoutOrElse(effect, { duration, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerDeadline = (options?: { readonly default?: Duration.Input | undefined; readonly max?: Duration.Input | undefined }) => {
    const bounds = { fallback: Duration.fromInputUnsafe(options?.default ?? Duration.infinity), cap: Duration.fromInputUnsafe(options?.max ?? Duration.infinity) };
    return Layer.succeed(Deadline, (effect, { headers, rpc }) => Effect.flatMap(limit(headers, bounds, rpc._tag), (duration) => bound(effect, duration, rpc._tag)));
};

const layerDeadlineClient = (timeout: Duration.Input) => {
    const configured = Duration.fromInputUnsafe(timeout);
    return RpcMiddleware.layerClient(Deadline, ({ rpc, request, next }) =>
        Effect.flatMap(limit(request.headers, { fallback: configured, cap: configured }, rpc._tag), (duration) => bound(next(Duration.isFinite(duration) ? { ...request, headers: Headers.set(request.headers, HEADER, `${Math.ceil(Duration.toMillis(duration))}`) } : request), duration, rpc._tag)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deadline, layerDeadline, layerDeadlineClient };
