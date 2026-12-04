import { Buffer } from 'node:buffer';
import { type BigIntStats, closeSync, constants, fstatSync, mkdirSync, openSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import process from 'node:process';
import { Array, ByteSize, Clock, Duration, Effect, Formatter, Logger, MutableRef, Option, Predicate, Result, Schema, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Target {
    readonly file: string;
    readonly directory: string;
    readonly maxBytes: bigint;
    readonly ageNs: bigint;
    readonly backups: number;
    readonly clock: Clock.Clock;
}

interface WriterState {
    readonly handle: MutableRef.MutableRef<Option.Option<{ readonly fd: number; readonly dev: bigint; readonly ino: bigint }>>;
    readonly hasFailed: MutableRef.MutableRef<boolean>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCK = { staleMs: 30_000n, attempts: 50, waitMs: 10, darwinExlock: 0x20 };
const SLEEP_CELL = new Int32Array(new SharedArrayBuffer(4));

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const PositiveIntString = Schema.String.check(Schema.isPattern(/^[1-9][0-9]*$/u));
const PositiveIntFromString = PositiveIntString.pipe(Schema.decodeTo(Schema.FiniteFromString), Schema.decodeTo(PositiveInt));
const PositiveByteSize = Schema.ByteSize.check(Schema.makeFilter(ByteSize.isGreaterThan(ByteSize.zero), { expected: 'a positive byte size' }));
const PositiveDuration = Schema.Duration.check(Schema.makeFilter((value) => Duration.isFinite(value) && Duration.isPositive(value), { expected: 'a positive finite duration' }));

class RotatingFile extends Schema.Class<RotatingFile, { readonly brand: unique symbol }>('RotatingFile')({
    size: PositiveByteSize.pipe(Schema.withConstructorDefault(Effect.succeed(ByteSize.mebibytes(8)))),
    age: PositiveDuration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.days(1)))),
    backups: PositiveInt.pipe(Schema.withConstructorDefault(Effect.succeed(7))),
}) {
    static readonly Size = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.ByteSizeFromString, PositiveIntString.pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.decodeTo(Schema.ByteSizeFromBigInt))])), Schema.decodeTo(PositiveByteSize));
    static readonly Age = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.DurationFromString, Schema.DurationFromIsoString, PositiveIntFromString.pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.transform({ decode: Duration.seconds, encode: Duration.toSeconds })))])), Schema.decodeTo(PositiveDuration));
    static readonly Backups = Schema.Trim.pipe(Schema.decodeTo(PositiveIntFromString));

    toLogger<Message>(self: Logger.Logger<Message, string>, file: string) {
        return Clock.clockWith((clock) => Effect.sync(() => createWriter(self, file, this, clock))).pipe(
            Effect.acquireDisposable,
            Effect.map(({ log }) => Logger.make(log)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const backupPath = (file: string, index: number) => (index === 0 ? file : `${file}.${index}`);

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

const acquireLockFile = (target: Target, held: DisposableStack) => {
    mkdirSync(target.directory, { recursive: true, mode: 0o700 });
    const lockPath = `${target.file}.lock`;
    for (let attempt = 0; attempt < LOCK.attempts; attempt += 1) {
        const opened = Result.try(() => openSync(lockPath, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY, 0o600));
        if (Result.isSuccess(opened)) {
            using lockFd = new DisposableStack();
            const stat = fstatSync(lockFd.adopt(opened.success, closeSync), { bigint: true });
            held.defer(() => {
                if (isSameFile(statSync(lockPath, { bigint: true, throwIfNoEntry: false }), stat)) {
                    rmSync(lockPath, { force: true });
                }
            });
            return;
        }
        const isExists = Predicate.isObject(opened.failure) && Predicate.hasProperty(opened.failure, 'code') && opened.failure.code === 'EEXIST';
        if (!isExists || attempt + 1 >= LOCK.attempts) {
            throw opened.failure;
        }
        const stat = statSync(lockPath, { bigint: true, throwIfNoEntry: false });
        if (stat !== undefined && stat.mtimeMs <= BigInt(target.clock.currentTimeMillisUnsafe()) - LOCK.staleMs) {
            rmSync(lockPath, { force: true });
        } else if (stat !== undefined) {
            Atomics.wait(SLEEP_CELL, 0, 0, LOCK.waitMs);
        }
    }
};

const rotate = (target: Target, bytes: bigint, expiryNs: bigint) => {
    using held = new DisposableStack();
    const locked = process.platform === 'darwin' ? held.adopt(openAppend(target.file, target.directory, LOCK.darwinExlock), ({ fd }) => closeSync(fd)) : undefined;
    if (locked === undefined) {
        acquireLockFile(target, held);
    }
    const active = statSync(target.file, { bigint: true, throwIfNoEntry: false });
    if (locked !== undefined && !isSameFile(active, locked.stat)) {
        return openAppend(target.file, target.directory);
    }
    const shifting = active !== undefined && isRotationDue(active, bytes, expiryNs, target.maxBytes);
    for (const index of Array.makeBy(shifting ? target.backups + 1 : target.backups, (step) => target.backups - step)) {
        const path = backupPath(target.file, index);
        const stat = statSync(path, { bigint: true, throwIfNoEntry: false });
        if (stat !== undefined && ((shifting && index === target.backups) || stat.mtimeNs <= expiryNs)) {
            rmSync(path, { force: true });
        } else if (stat !== undefined && shifting) {
            renameSync(path, backupPath(target.file, index + 1));
        }
    }
    return openAppend(target.file, target.directory);
};

const acquire = (target: Target, handle: WriterState['handle'], bytes: bigint, expiryNs: bigint) => {
    const previous = MutableRef.getAndSet(handle, Option.none());
    if (Option.isNone(previous)) {
        return rotate(target, bytes, expiryNs);
    }
    using held = new DisposableStack();
    held.adopt(previous.value.fd, closeSync);
    const found = statSync(target.file, { bigint: true, throwIfNoEntry: false });
    const reused = isSameFile(found, previous.value);
    if (reused && !isRotationDue(found, bytes, expiryNs, target.maxBytes)) {
        held.move();
        return { fd: previous.value.fd, stat: found };
    }
    held.dispose();
    if (reused) {
        return rotate(target, bytes, expiryNs);
    }
    const opened = openAppend(target.file, target.directory);
    if (!isRotationDue(opened.stat, bytes, expiryNs, target.maxBytes)) {
        return opened;
    }
    closeSync(opened.fd);
    return rotate(target, bytes, expiryNs);
};

const appendRecord = <Message>(target: Target, state: WriterState, self: Logger.Logger<Message, string>, entry: Logger.Options<Message>) => {
    const written = Result.try(() => {
        const payload = Buffer.from(`${self.log(entry)}\n`);
        using pending = new DisposableStack();
        const current = acquire(target, state.handle, BigInt(payload.byteLength), BigInt(entry.date.getTime()) * 1_000_000n - target.ageNs);
        pending.adopt(current.fd, closeSync);
        writeFileSync(current.fd, payload);
        pending.move();
        MutableRef.set(state.handle, Option.some({ fd: current.fd, dev: current.stat.dev, ino: current.stat.ino }));
    });
    if (Result.isSuccess(written)) {
        MutableRef.set(state.hasFailed, false);
        return;
    }
    if (!MutableRef.getAndSet(state.hasFailed, true)) {
        Result.try(() => process.stderr.write(`${target.file}: log record append failed, ${Formatter.format(written.failure)}\n`));
    }
};

const createWriter = <Message>(self: Logger.Logger<Message, string>, file: string, { size, age, backups }: RotatingFile, clock: Clock.Clock) => {
    const target: Target = { file, directory: dirname(file), maxBytes: ByteSize.toBigInt(size), ageNs: Duration.toNanosUnsafe(age), backups, clock };
    const state: WriterState = { handle: MutableRef.make(Option.none()), hasFailed: MutableRef.make(false) };
    return {
        [Symbol.dispose]: () => {
            const held = MutableRef.getAndSet(state.handle, Option.none());
            if (Option.isSome(held)) {
                closeSync(held.value.fd);
            }
        },
        log: (entry: Logger.Options<Message>) => appendRecord(target, state, self, entry),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RotatingFile };
