import { Array, ByteSize, type Config, Duration, Effect, Layer, Option, Order, pipe, Predicate, Result, String } from 'effect';
import { ObjectStorageError } from '#/errors';
import { ObjectStorage } from '#/storage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const preconditionFails = (current: Option.Option<{ readonly etag?: string | undefined }>, { ifMatch, ifNoneMatch }: { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: '*' | undefined }) =>
    (ifNoneMatch === '*' && Option.isSome(current)) || (ifMatch !== undefined && !Option.exists(current, ({ etag }) => ifMatch === '*' || etag === ifMatch));

const Provider = {
    layers: <C, E, R>(make: (config: C) => Effect.Effect<ObjectStorage['Service'], E, R>) => ({
        layer: (config: C) => Layer.effect(ObjectStorage, make(config)),
        layerConfig: (config: Config.Config<C>) => config.pipe(Effect.flatMap(make), Layer.effect(ObjectStorage)),
    }),
    signExpiry: (key: string, expiresIn: Duration.Input = Duration.minutes(15), maximum: Duration.Duration = Duration.days(7)) =>
        Duration.fromInputUnsafe(expiresIn).pipe(Duration.max(Duration.seconds(1)), Option.liftPredicate(Predicate.and(Duration.isFinite, Duration.isLessThanOrEqualTo(maximum))), Effect.fromOption(ObjectStorageError.of({ _tag: 'ExpiryOutOfRange' }, 'sign', key))),
    preconditionFails,
    resolveRead: <I extends { readonly key: string; readonly size: ByteSize.ByteSize; readonly etag?: string | undefined }>(info: I, { range, ifMatch }: { readonly range?: { readonly start: number; readonly end?: number | undefined } | undefined; readonly ifMatch?: string | undefined }) => {
        const size = ByteSize.toNumberUnsafe(info.size);
        const served = Result.liftPredicate(Option.fromUndefinedOr(range).pipe(Option.map(({ start, end = size - 1 }) => ({ start, end: Math.min(end, size - 1) }))), Predicate.not(Option.exists(({ start }) => start >= size)), () => ObjectStorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', info.key)());
        return preconditionFails(Option.some(info), { ifMatch })
            ? Effect.fail(ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'get', info.key)())
            : Effect.fromResult(served).pipe(
                  Effect.map((held) => ({
                      info: {
                          ...info,
                          ...held.pipe(
                              Option.map(({ start, end }) => ({ size: ByteSize.bytes(end - start + 1) })),
                              Option.getOrUndefined,
                          ),
                      },
                      range: held,
                  })),
              );
    },
    groupEntries: <A extends { readonly key: string }>(items: Iterable<A>, { prefix = '', delimiter }: { readonly prefix?: string | undefined; readonly delimiter?: string | undefined }) =>
        Array.dedupeAdjacent(
            [...items]
                .filter(({ key }) => key.startsWith(prefix))
                .toSorted(Order.mapInput(Order.String, ({ key }: A) => key))
                .map((info) =>
                    pipe(
                        Option.fromUndefinedOr(delimiter),
                        Option.flatMap((separator) => Option.map(String.indexOf(separator, prefix.length)(info.key), (cut) => info.key.slice(0, cut + separator.length))),
                        Option.getOrElse((): A | string => info),
                    ),
                ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Provider };
