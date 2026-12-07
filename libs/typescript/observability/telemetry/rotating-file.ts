import { Buffer } from 'node:buffer';
import { type BigIntStats, constants } from 'node:fs';
import { type FileHandle, mkdir, open, rename, rm, stat } from 'node:fs/promises';
import { dirname } from 'node:path';
import process from 'node:process';
import { Array, ByteSize, Clock, Duration, Effect, Formatter, Function, Logger, Option, Predicate, Ref, Schedule, Schema, SchemaTransformation, Semaphore } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type OpenHandle = Pick<BigIntStats, 'dev' | 'ino'> & { readonly handle: FileHandle };

interface LogRotation {
    readonly file: string;
    readonly directory: string;
    readonly maxBytes: bigint;
    readonly ageNs: bigint;
    readonly backups: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULTS = { size: ByteSize.mebibytes(8), age: Duration.days(1), backups: 7, batchWindow: Duration.millis(100) };
const LOCK = { attempts: 50, staleAge: Duration.seconds(30), retryWait: Duration.millis(10) };

// --- [MODELS] --------------------------------------------------------------------------

const PositiveIntString = Schema.String.check(Schema.isPattern(/^[1-9][0-9]*$/u));
const PositiveIntFromString = PositiveIntString.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt())));
const PositiveByteSize = Schema.ByteSize.check(Schema.makeFilter(ByteSize.isGreaterThan(ByteSize.zero), { expected: 'a positive byte size' }));
const PositiveDuration = Schema.Duration.check(Schema.makeFilter((value) => Duration.isFinite(value) && Duration.isPositive(value), { expected: 'a positive finite duration' }));

class Policy extends Schema.Opaque<Policy>()(Schema.Struct({ size: PositiveByteSize, age: PositiveDuration, backups: Schema.Int.check(Schema.isGreaterThan(0)) })) {}

const Size = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.ByteSizeFromString, PositiveIntString.pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.decodeTo(Schema.ByteSizeFromBigInt))])), Schema.decodeTo(PositiveByteSize));
const Age = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.DurationFromString, Schema.DurationFromIsoString, PositiveIntFromString.pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.transform({ decode: Duration.seconds, encode: Duration.toSeconds })))])), Schema.decodeTo(PositiveDuration));
const Backups = Schema.Trim.pipe(Schema.decodeTo(PositiveIntFromString));

// --- [ERRORS] --------------------------------------------------------------------------

class RotationError extends Schema.TaggedError<RotationError, { readonly brand: unique symbol }>()('RotationError', { retryable: Schema.Boolean, cause: Schema.Unknown }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const backupPath = (file: string, index: number) => (index === 0 ? file : `${file}.${index}`);
const isErrno = (cause: unknown, code: string) => Predicate.hasProperty(cause, 'code') && cause.code === code;
const toRotationError = (retryable: boolean) => (cause: unknown) => RotationError.make({ retryable, cause });
const fsOp = <A>(run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: toRotationError(false) });

const statPath = (file: string): Effect.Effect<Option.Option<BigIntStats>, RotationError> =>
    fsOp(() => stat(file, { bigint: true })).pipe(
        Effect.asSome,
        Effect.catchIf(
            (error) => isErrno(error.cause, 'ENOENT'),
            () => Effect.succeedNone,
        ),
    );

const isSameFile = (current: Option.Option<BigIntStats>, target: Pick<BigIntStats, 'dev' | 'ino'>) => Option.exists(current, (info) => info.dev === target.dev && info.ino === target.ino);
const isRotationDue = (info: BigIntStats, bytes: bigint, expiryNs: bigint, maxBytes: bigint) => info.size > 0n && (info.size + bytes > maxBytes || (info.birthtimeNs > 0n ? info.birthtimeNs : info.mtimeNs) <= expiryNs);
const closeHandle = (handle: FileHandle) => Effect.ignore(fsOp(() => handle.close()));

const openAppend = Effect.fnUntraced(function* (file: string, directory: string) {
    yield* fsOp(() => mkdir(directory, { recursive: true, mode: 0o700 }));
    const handle = yield* fsOp(() => open(file, constants.O_WRONLY | constants.O_APPEND | constants.O_CREAT, 0o600));
    const info = yield* fsOp(() => handle.stat({ bigint: true })).pipe(Effect.onError(() => closeHandle(handle)));
    return { handle, stat: info };
});

const writeAll = (handle: FileHandle, payload: Buffer, offset = 0): Effect.Effect<void, RotationError> =>
    offset >= payload.byteLength
        ? Effect.void
        : fsOp(() => handle.write(payload, offset, payload.byteLength - offset)).pipe(Effect.flatMap(({ bytesWritten }) => (bytesWritten > 0 ? writeAll(handle, payload, offset + bytesWritten) : Effect.fail(RotationError.make({ retryable: false, cause: new Error('short write to log file') })))));

const evictStaleLock = Effect.fnUntraced(function* (lockPath: string) {
    const existing = yield* statPath(lockPath);
    const cutoffNs = (yield* Clock.currentTimeNanos) - Duration.toNanosUnsafe(LOCK.staleAge);
    const removeIfSame = (stale: BigIntStats) => statPath(lockPath).pipe(Effect.flatMap((rechecked) => (isSameFile(rechecked, stale) ? Effect.ignore(fsOp(() => rm(lockPath, { force: true }))) : Effect.void)));
    yield* existing.pipe(
        Option.filter((info) => info.mtimeNs <= cutoffNs),
        Option.match({ onNone: Function.constant(Effect.void), onSome: removeIfSame }),
    );
});

const acquireLockFile = Effect.fnUntraced(function* (rotation: LogRotation) {
    yield* fsOp(() => mkdir(rotation.directory, { recursive: true, mode: 0o700 }));
    const lockPath = `${rotation.file}.lock`;
    const tryCreateLock = Effect.tryPromise({
        try: () => open(lockPath, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY, 0o600),
        catch: (cause) => RotationError.make({ retryable: isErrno(cause, 'EEXIST'), cause }),
    }).pipe(
        Effect.flatMap((lockHandle) => fsOp(() => lockHandle.stat({ bigint: true })).pipe(Effect.ensuring(closeHandle(lockHandle)))),
        Effect.tapError((error) => (error.retryable ? evictStaleLock(lockPath) : Effect.void)),
    );
    const releaseLock = (lockStat: BigIntStats) =>
        statPath(lockPath).pipe(
            Effect.flatMap((current) => (isSameFile(current, lockStat) ? fsOp(() => rm(lockPath, { force: true })) : Effect.void)),
            Effect.ignore,
        );
    return yield* Effect.acquireRelease(tryCreateLock.pipe(Effect.retry({ while: (error) => error.retryable, times: LOCK.attempts - 1, schedule: Schedule.spaced(LOCK.retryWait) })), releaseLock);
});

const shiftBackupSlot = (rotation: LogRotation, shifting: boolean, expiryNs: bigint) =>
    Effect.fnUntraced(function* (index: number) {
        const path = backupPath(rotation.file, index);
        const info = yield* statPath(path);
        const shiftEntry = (entry: BigIntStats) => {
            const shiftAction = shifting ? fsOp(() => rename(path, backupPath(rotation.file, index + 1))) : Effect.void;
            return (shifting && index === rotation.backups) || entry.mtimeNs <= expiryNs ? fsOp(() => rm(path, { force: true })) : shiftAction;
        };
        yield* Option.match(info, { onNone: Function.constant(Effect.void), onSome: shiftEntry });
    });

const rotate = Effect.fnUntraced(function* (rotation: LogRotation, bytes: bigint, expiryNs: bigint) {
    yield* Effect.scoped(
        Effect.gen(function* () {
            yield* acquireLockFile(rotation);
            const active = yield* statPath(rotation.file);
            const shifting = Option.exists(active, (info) => isRotationDue(info, bytes, expiryNs, rotation.maxBytes));
            const indices = Array.makeBy(shifting ? rotation.backups + 1 : rotation.backups, (step) => rotation.backups - step);
            yield* Effect.forEach(indices, shiftBackupSlot(rotation, shifting, expiryNs), { discard: true });
        }),
    );
    return yield* openAppend(rotation.file, rotation.directory);
});

const reopenOrRotate = Effect.fnUntraced(function* (rotation: LogRotation, bytes: bigint, expiryNs: bigint) {
    const opened = yield* openAppend(rotation.file, rotation.directory);
    return isRotationDue(opened.stat, bytes, expiryNs, rotation.maxBytes) ? yield* closeHandle(opened.handle).pipe(Effect.andThen(rotate(rotation, bytes, expiryNs))) : opened;
});

const acquire = Effect.fnUntraced(function* (rotation: LogRotation, handleRef: Ref.Ref<Option.Option<OpenHandle>>, bytes: bigint, expiryNs: bigint) {
    const previous = yield* Ref.getAndSet(handleRef, Option.none());
    return yield* Option.match(previous, {
        onNone: () => rotate(rotation, bytes, expiryNs),
        onSome: Effect.fnUntraced(function* (held) {
            const found = yield* statPath(rotation.file);
            const sameFile = Option.filter(found, (info) => info.dev === held.dev && info.ino === held.ino);
            return yield* Option.match(sameFile, {
                onNone: () => closeHandle(held.handle).pipe(Effect.andThen(reopenOrRotate(rotation, bytes, expiryNs))),
                onSome: (info) => (isRotationDue(info, bytes, expiryNs, rotation.maxBytes) ? closeHandle(held.handle).pipe(Effect.andThen(rotate(rotation, bytes, expiryNs))) : Effect.succeed({ handle: held.handle, stat: info })),
            });
        }),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const toLogger = Effect.fnUntraced(function* <Message>(
    self: Logger.Logger<Message, string>,
    file: string,
    options?: {
        readonly size?: ByteSize.ByteSize | undefined;
        readonly age?: Duration.Duration | undefined;
        readonly backups?: number | undefined;
        readonly batchWindow?: Duration.Input | undefined;
    },
) {
    const { size, age, backups } = yield* Schema.decodeEffect(Policy)({ size: options?.size ?? DEFAULTS.size, age: options?.age ?? DEFAULTS.age, backups: options?.backups ?? DEFAULTS.backups }).pipe(Effect.orDie);
    const rotation: LogRotation = { file, directory: dirname(file), maxBytes: ByteSize.toBigInt(size), ageNs: Duration.toNanosUnsafe(age), backups };
    const handleRef = Ref.makeUnsafe<Option.Option<OpenHandle>>(Option.none());
    const hasFailed = Ref.makeUnsafe(false);
    const writeLock = Semaphore.makeUnsafe(1);
    const closeCached = writeLock.withPermit(Ref.getAndSet(handleRef, Option.none()).pipe(Effect.flatMap(Option.match({ onNone: Function.constant(Effect.void), onSome: ({ handle }) => closeHandle(handle) }))));
    yield* Effect.addFinalizer(() => closeCached);
    const reportFailure = (error: RotationError) => Ref.getAndSet(hasFailed, true).pipe(Effect.flatMap((alreadyReported) => Effect.ignore(Effect.sync(() => process.stderr.write(`${rotation.file}: log record append failed, ${Formatter.format(error.cause)}\n`))).pipe(Effect.when(Effect.succeed(!alreadyReported)))));
    const writeBatch = Effect.fnUntraced(
        function* (lines: readonly string[]) {
            const payload = Buffer.from(`${lines.join('\n')}\n`);
            const expiryNs = (yield* Clock.currentTimeNanos) - rotation.ageNs;
            const current = yield* acquire(rotation, handleRef, BigInt(payload.byteLength), expiryNs);
            yield* writeAll(current.handle, payload).pipe(Effect.onError(() => closeHandle(current.handle)));
            yield* Ref.set(handleRef, Option.some({ handle: current.handle, dev: current.stat.dev, ino: current.stat.ino }));
            yield* Ref.set(hasFailed, false);
        },
        writeLock.withPermit,
        Effect.catch(reportFailure),
    );
    return yield* Logger.batched(self, {
        window: options?.batchWindow ?? DEFAULTS.batchWindow,
        flush: (lines) => (Array.isReadonlyArrayEmpty(lines) ? Effect.void : writeBatch(lines)),
    });
});

const RotatingFile = { Size, Age, Backups, toLogger } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RotatingFile };
