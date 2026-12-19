import { Array, ByteSize, type Config, Duration, Effect, Layer, Option, Order, pipe, Predicate, String } from 'effect';
import { ObjectStorageError } from '#/errors';
import { ObjectStorage } from '#/storage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const precondition = (current: Option.Option<{ readonly etag?: string | undefined }>, { ifMatch, ifNoneMatch, operation, key }: { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: '*' | undefined; readonly operation: ObjectStorageError['operation']; readonly key: string }) =>
    current.pipe(
        Effect.succeed,
        Effect.filterOrFail(
            (held) => (ifNoneMatch !== '*' || Option.isNone(held)) && (ifMatch === undefined || Option.exists(held, ({ etag }) => ifMatch === '*' || etag === ifMatch)),
            () => ObjectStorageError.of({ _tag: 'PreconditionFailed' }, operation, key)(),
        ),
    );

const Provider = {
    layers: <C, E, R>(make: (config: C) => Effect.Effect<ObjectStorage['Service'], E, R>) => ({ layer: (config: C) => Layer.effect(ObjectStorage, make(config)), layerConfig: (config: Config.Config<C>) => config.pipe(Effect.flatMap(make), Layer.effect(ObjectStorage)) }),
    signExpiry: (key: string, expiresIn: Duration.Input = Duration.minutes(15), maximum: Duration.Duration = Duration.days(7)) =>
        Duration.fromInputUnsafe(expiresIn).pipe(Duration.max(Duration.seconds(1)), Option.liftPredicate(Predicate.and(Duration.isFinite, Duration.isLessThanOrEqualTo(maximum))), Effect.fromOption(ObjectStorageError.of({ _tag: 'ExpiryOutOfRange' }, 'sign', key))),
    ifFound: <A, B, R>(read: Effect.Effect<A, ObjectStorageError, R>, decode: (reply: A) => B) =>
        read.pipe(
            Effect.map((reply) => Option.some(decode(reply))),
            Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.succeedNone),
        ),
    rangeHeader: ({ start, end }: NonNullable<NonNullable<Parameters<ObjectStorage['Service']['get']>[1]>['range']>) => `bytes=${start}-${end ?? ''}`,
    precondition,
    resolveRead: <I extends { readonly key: string; readonly size: ByteSize.ByteSize; readonly etag?: string | undefined }>(info: I, { range, ifMatch }: { readonly range?: { readonly start: number; readonly end?: number | undefined } | undefined; readonly ifMatch?: string | undefined }) => {
        const size = ByteSize.toNumberUnsafe(info.size);
        const bounded = Option.map(Option.fromUndefinedOr(range), ({ start, end = size - 1 }) => ({ start, end: Math.min(end, size - 1) }));
        return precondition(Option.some(info), { ifMatch, operation: 'get', key: info.key }).pipe(
            Effect.filterOrFail(
                () => !Option.exists(bounded, ({ start }) => start >= size),
                () => ObjectStorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', info.key)(),
            ),
            Effect.map(() => ({ info: { ...info, size: bounded.pipe(Option.match({ onNone: () => size, onSome: ({ start, end }) => end - start + 1 }), ByteSize.bytes) }, range: bounded })),
        );
    },
    groupEntries: <A extends { readonly key: string }>(items: Iterable<A>, { prefix = '', delimiter }: { readonly prefix?: string | undefined; readonly delimiter?: string | undefined }) =>
        pipe(
            items,
            Array.filter(({ key }) => key.startsWith(prefix)),
            Array.sortWith(({ key }) => key, Order.String),
            Array.map((info) =>
                Option.fromUndefinedOr(delimiter).pipe(
                    Option.flatMap((separator) => Option.map(String.indexOf(separator, prefix.length)(info.key), (cut) => info.key.slice(0, cut + separator.length))),
                    Option.getOrElse((): A | string => info),
                ),
            ),
            Array.dedupeAdjacent,
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Provider };
