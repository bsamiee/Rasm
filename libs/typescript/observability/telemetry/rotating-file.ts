import { Buffer } from 'node:buffer';
import { type BigIntStats, closeSync, constants, fstatSync, mkdirSync, openSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import process from 'node:process';
import { Array, ByteSize, Clock, Duration, Effect, Formatter, Logger, MutableRef, Option, Predicate, Result, Schema, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type OpenHandle = Pick<BigIntStats, 'dev' | 'ino'> & { readonly fd: number };

interface LogRotation {
    readonly file: string;
    readonly directory: string;
    readonly maxBytes: bigint;
    readonly ageNs: bigint;
    readonly backups: number;
    readonly clock: Clock.Clock;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULTS = { size: ByteSize.mebibytes(8), age: Duration.days(1), backups: 7 };
const LOCK_ATTEMPTS = 50;
const STALE_LOCK_AGE = Duration.seconds(30);
const LOCK_RETRY_WAIT = Duration.millis(10);

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const PositiveIntString = Schema.String.check(Schema.isPattern(/^[1-9][0-9]*$/u));
const PositiveIntFromString = PositiveIntString.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt())));
const PositiveByteSize = Schema.ByteSize.check(Schema.makeFilter(ByteSize.isGreaterThan(ByteSize.zero), { expected: 'a positive byte size' }));
const PositiveDuration = Schema.Duration.check(Schema.makeFilter((value) => Duration.isFinite(value) && Duration.isPositive(value), { expected: 'a positive finite duration' }));

const Policy = Schema.Struct({ size: PositiveByteSize, age: PositiveDuration, backups: PositiveInt });
const Size = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.ByteSizeFromString, PositiveIntString.pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.decodeTo(Schema.ByteSizeFromBigInt))])), Schema.decodeTo(PositiveByteSize));
const Age = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.DurationFromString, Schema.DurationFromIsoString, PositiveIntFromString.pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.transform({ decode: Duration.seconds, encode: Duration.toSeconds })))])), Schema.decodeTo(PositiveDuration));
const Backups = Schema.Trim.pipe(Schema.decodeTo(PositiveIntFromString));

// --- [OPERATIONS] ----------------------------------------------------------------------

const backupPath = (file: string, index: number) => (index === 0 ? file : `${file}.${index}`);

const statPath = (file: string) => statSync(file, { bigint: true, throwIfNoEntry: false });

const isSameFile = (stat: BigIntStats | undefined, target: Pick<BigIntStats, 'dev' | 'ino'>): stat is BigIntStats => stat !== undefined && stat.dev === target.dev && stat.ino === target.ino;

const isRotationDue = (stat: BigIntStats, bytes: bigint, expiryNs: bigint, maxBytes: bigint) => stat.size > 0n && (stat.size + bytes > maxBytes || (stat.birthtimeNs > 0n ? stat.birthtimeNs : stat.mtimeNs) <= expiryNs);

const openAppend = (file: string, directory: string, flags = 0) => {
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    using cleanup = new DisposableStack();
    const fd = cleanup.adopt(openSync(file, constants.O_WRONLY | constants.O_APPEND | constants.O_CREAT | flags, 0o600), closeSync);
    const stat = fstatSync(fd, { bigint: true });
    cleanup.move();
    return { fd, stat };
};

const acquireLockFile = (rotation: LogRotation, held: DisposableStack, attempt = 0, sleepCell?: Int32Array): void => {
    if (attempt === 0) {
        mkdirSync(rotation.directory, { recursive: true, mode: 0o700 });
    }
    const lockPath = `${rotation.file}.lock`;
    const opened = Result.try(() => openSync(lockPath, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY, 0o600));
    if (Result.isSuccess(opened)) {
        using lockFd = new DisposableStack();
        const stat = fstatSync(lockFd.adopt(opened.success, closeSync), { bigint: true });
        held.defer(() => {
            if (isSameFile(statPath(lockPath), stat)) {
                rmSync(lockPath, { force: true });
            }
        });
        return;
    }
    const isExists = Predicate.hasProperty(opened.failure, 'code') && opened.failure.code === 'EEXIST';
    if (!isExists || attempt + 1 >= LOCK_ATTEMPTS) {
        throw opened.failure;
    }
    const stat = statPath(lockPath);
    const cell = sleepCell ?? new Int32Array(new SharedArrayBuffer(4));
    if (stat !== undefined && stat.mtimeNs <= rotation.clock.currentTimeNanosUnsafe() - Duration.toNanosUnsafe(STALE_LOCK_AGE) && isSameFile(statPath(lockPath), stat)) {
        rmSync(lockPath, { force: true });
    } else if (stat !== undefined) {
        Atomics.wait(cell, 0, 0, Duration.toMillis(LOCK_RETRY_WAIT));
    }
    acquireLockFile(rotation, held, attempt + 1, cell);
};

const rotate = (rotation: LogRotation, bytes: bigint, expiryNs: bigint) => {
    using held = new DisposableStack();
    const locked = process.platform === 'darwin' ? held.adopt(openAppend(rotation.file, rotation.directory, 0x20), ({ fd }) => closeSync(fd)) : undefined;
    if (locked === undefined) {
        acquireLockFile(rotation, held);
    }
    const active = statPath(rotation.file);
    if (locked !== undefined && !isSameFile(active, locked.stat)) {
        return openAppend(rotation.file, rotation.directory);
    }
    const shifting = active !== undefined && isRotationDue(active, bytes, expiryNs, rotation.maxBytes);
    Array.makeBy(shifting ? rotation.backups + 1 : rotation.backups, (step) => rotation.backups - step).forEach((index) => {
        const path = backupPath(rotation.file, index);
        const stat = statPath(path);
        if (stat === undefined) {
            return;
        }
        if ((shifting && index === rotation.backups) || stat.mtimeNs <= expiryNs) {
            rmSync(path, { force: true });
        } else if (shifting) {
            renameSync(path, backupPath(rotation.file, index + 1));
        }
    });
    return openAppend(rotation.file, rotation.directory);
};

const acquire = (rotation: LogRotation, handle: MutableRef.MutableRef<Option.Option<OpenHandle>>, bytes: bigint, expiryNs: bigint) => {
    const previous = MutableRef.getAndSet(handle, Option.none());
    if (Option.isNone(previous)) {
        return rotate(rotation, bytes, expiryNs);
    }
    using held = new DisposableStack();
    held.adopt(previous.value.fd, closeSync);
    const found = statPath(rotation.file);
    const reused = isSameFile(found, previous.value);
    if (reused && !isRotationDue(found, bytes, expiryNs, rotation.maxBytes)) {
        held.move();
        return { fd: previous.value.fd, stat: found };
    }
    held.dispose();
    if (reused) {
        return rotate(rotation, bytes, expiryNs);
    }
    const opened = openAppend(rotation.file, rotation.directory);
    if (!isRotationDue(opened.stat, bytes, expiryNs, rotation.maxBytes)) {
        return opened;
    }
    closeSync(opened.fd);
    return rotate(rotation, bytes, expiryNs);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const toLogger = Effect.fnUntraced(function* <Message>(self: Logger.Logger<Message, string>, file: string, options?: { readonly size?: ByteSize.ByteSize | undefined; readonly age?: Duration.Duration | undefined; readonly backups?: number | undefined }) {
    const { size, age, backups } = yield* Schema.decodeEffect(Policy)({ size: options?.size ?? DEFAULTS.size, age: options?.age ?? DEFAULTS.age, backups: options?.backups ?? DEFAULTS.backups }).pipe(Effect.orDie);
    const clock = yield* Clock.Clock;
    const rotation: LogRotation = { file, directory: dirname(file), maxBytes: ByteSize.toBigInt(size), ageNs: Duration.toNanosUnsafe(age), backups, clock };
    const handle = MutableRef.make<Option.Option<OpenHandle>>(Option.none());
    const disposed = MutableRef.make(false);
    const hasFailed = MutableRef.make(false);
    const writer = yield* Effect.acquireDisposable(
        Effect.succeed({
            [Symbol.dispose]: () => {
                MutableRef.set(disposed, true);
                const held = MutableRef.getAndSet(handle, Option.none());
                if (Option.isSome(held)) {
                    Result.try(() => closeSync(held.value.fd));
                }
            },
            log: (entry: Logger.Options<Message>) => {
                const written = Result.try(() => {
                    const payload = Buffer.from(`${self.log(entry)}\n`);
                    using pending = new DisposableStack();
                    const current = acquire(rotation, handle, BigInt(payload.byteLength), Duration.toNanosUnsafe(Duration.millis(entry.date.getTime())) - rotation.ageNs);
                    pending.adopt(current.fd, closeSync);
                    writeFileSync(current.fd, payload);
                    if (!MutableRef.get(disposed)) {
                        pending.move();
                        MutableRef.set(handle, Option.some({ fd: current.fd, dev: current.stat.dev, ino: current.stat.ino }));
                    }
                });
                if (Result.isSuccess(written)) {
                    MutableRef.set(hasFailed, false);
                    return;
                }
                if (!MutableRef.getAndSet(hasFailed, true)) {
                    Result.try(() => process.stderr.write(`${rotation.file}: log record append failed, ${Formatter.format(written.failure)}\n`));
                }
            },
        }),
    );
    return Logger.make(writer.log);
});

const RotatingFile = { Size, Age, Backups, toLogger } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RotatingFile };
