import { Buffer } from 'node:buffer';
import { closeSync, constants, fstatSync, mkdirSync, openSync, renameSync, rmSync, type Stats, statSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import process from 'node:process';
import { Array, ByteSize, Duration, Effect, Formatter, Logger, MutableRef, Option, Predicate, Result, Schema, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Target {
    readonly file: string;
    readonly directory: string;
    readonly maxBytes: bigint;
    readonly ageMs: number;
    readonly backups: number;
}

interface WriterState {
    readonly handle: MutableRef.MutableRef<Option.Option<{ readonly fd: number; readonly dev: number; readonly ino: number }>>;
    readonly hasFailed: MutableRef.MutableRef<boolean>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCK = { staleMs: 30_000, attempts: 5, waitMs: 10, darwinExlock: 0x20 } as const;
const SLEEP_CELL = new Int32Array(new SharedArrayBuffer(4));

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const PositiveIntString = Schema.String.check(Schema.isPattern(/^[1-9][0-9]*$/u));
const PositiveByteSize = Schema.ByteSize.check(Schema.makeFilter(ByteSize.isGreaterThan(ByteSize.zero), { expected: 'a positive byte size' }));
const PositiveDuration = Schema.Duration.check(Schema.makeFilter((value) => Duration.isFinite(value) && Duration.isPositive(value), { expected: 'a positive finite duration' }));

const Size = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.ByteSizeFromString, PositiveIntString.pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.decodeTo(Schema.ByteSizeFromBigInt))])), Schema.decodeTo(PositiveByteSize));

const SecondsFromString = PositiveIntString.pipe(Schema.decodeTo(Schema.FiniteFromString), Schema.decodeTo(PositiveInt), Schema.decodeTo(Schema.Duration, SchemaTransformation.transform({ decode: Duration.seconds, encode: Duration.toSeconds })));

const Age = Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.DurationFromString, Schema.DurationFromIsoString, SecondsFromString])), Schema.decodeTo(PositiveDuration));

class RotatingFile extends Schema.Class<RotatingFile, { readonly brand: unique symbol }>('RotatingFile')({
    size: PositiveByteSize.pipe(Schema.withConstructorDefault(Effect.succeed(ByteSize.mebibytes(8)))),
    age: PositiveDuration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.days(1)))),
    backups: PositiveInt.pipe(Schema.withConstructorDefault(Effect.succeed(7))),
}) {
    static readonly Size = Size;
    static readonly Age = Age;
    static readonly Backups = PositiveInt;

    toLogger<Message>(self: Logger.Logger<Message, string>, file: string) {
        return Effect.sync(() => createWriter(self, file, this)).pipe(
            Effect.acquireDisposable,
            Effect.map(({ log }) => Logger.make(log)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const backupPath = (file: string, index: number) => (index === 0 ? file : `${file}.${index}`);

const isSameFile = (stat: Stats | undefined, target: { readonly dev: number; readonly ino: number }): stat is Stats => stat !== undefined && stat.dev === target.dev && stat.ino === target.ino;

const isErrorCode = (error: unknown, code: string) => Predicate.isObject(error) && Predicate.hasProperty(error, 'code') && error.code === code;

const isRotationDue = (stat: Stats, bytes: number, expiry: number, maxBytes: bigint) => stat.size > 0 && (BigInt(stat.size) + BigInt(bytes) > maxBytes || (stat.birthtimeMs > 0 && stat.birthtimeMs <= expiry));

const openAppend = (file: string, directory: string, flags = 0) => {
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    using cleanup = new DisposableStack();
    const fd = cleanup.adopt(openSync(file, constants.O_WRONLY | constants.O_APPEND | constants.O_CREAT | flags, 0o600), closeSync);
    const stat = fstatSync(fd);
    cleanup.move();
    return { fd, stat };
};

const acquireLockFile = (file: string, directory: string, now: number, held: DisposableStack) => {
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    const lockPath = `${file}.lock`;
    for (let attempt = 0; attempt < LOCK.attempts; attempt += 1) {
        const opened = Result.try(() => openSync(lockPath, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY, 0o600));
        if (Result.isSuccess(opened)) {
            held.defer(() => rmSync(lockPath, { force: true }));
            held.adopt(opened.success, closeSync);
            return;
        }
        if (!isErrorCode(opened.failure, 'EEXIST') || attempt + 1 >= LOCK.attempts) {
            throw opened.failure;
        }
        const stat = statSync(lockPath, { throwIfNoEntry: false });
        if (stat !== undefined && stat.mtimeMs <= now - LOCK.staleMs) {
            rmSync(lockPath, { force: true });
        } else if (stat !== undefined) {
            Atomics.wait(SLEEP_CELL, 0, 0, LOCK.waitMs);
        }
    }
};

const rotate = (target: Target, bytes: number, now: number) => {
    const expiry = now - target.ageMs;
    using held = new DisposableStack();
    if (process.platform !== 'darwin') {
        acquireLockFile(target.file, target.directory, now, held);
    }
    const locked = held.adopt(openAppend(target.file, target.directory, process.platform === 'darwin' ? LOCK.darwinExlock : 0), ({ fd }) => closeSync(fd));
    if (!isSameFile(statSync(target.file, { throwIfNoEntry: false }), locked.stat)) {
        held.dispose();
        return openAppend(target.file, target.directory);
    }
    const shifting = isRotationDue(locked.stat, bytes, expiry, target.maxBytes);
    for (const index of Array.makeBy(shifting ? target.backups + 1 : target.backups, (step) => target.backups - step)) {
        const path = backupPath(target.file, index);
        const stat = statSync(path, { throwIfNoEntry: false });
        if (stat !== undefined && ((shifting && index === target.backups) || stat.mtimeMs <= expiry)) {
            rmSync(path, { force: true });
        } else if (stat !== undefined && shifting) {
            renameSync(path, backupPath(target.file, index + 1));
        }
    }
    held.dispose();
    return openAppend(target.file, target.directory);
};

const acquire = (target: Target, handle: WriterState['handle'], bytes: number, now: number) => {
    const expiry = now - target.ageMs;
    const previous = MutableRef.get(handle);
    if (Option.isNone(previous)) {
        return rotate(target, bytes, now);
    }
    const found = statSync(target.file, { throwIfNoEntry: false });
    const reused = isSameFile(found, previous.value);
    if (reused && !isRotationDue(found, bytes, expiry, target.maxBytes)) {
        return { fd: previous.value.fd, stat: found };
    }
    MutableRef.set(handle, Option.none());
    closeSync(previous.value.fd);
    if (reused) {
        return rotate(target, bytes, now);
    }
    const opened = openAppend(target.file, target.directory);
    if (!isRotationDue(opened.stat, bytes, expiry, target.maxBytes)) {
        return opened;
    }
    closeSync(opened.fd);
    return rotate(target, bytes, now);
};

const appendRecord = <Message>(target: Target, state: WriterState, self: Logger.Logger<Message, string>, entry: Logger.Options<Message>) => {
    const written = Result.try(() => {
        const payload = Buffer.from(`${self.log(entry)}\n`);
        const current = acquire(target, state.handle, payload.byteLength, entry.date.getTime());
        MutableRef.set(state.handle, Option.some({ fd: current.fd, dev: current.stat.dev, ino: current.stat.ino }));
        writeFileSync(current.fd, payload);
    });
    if (Result.isSuccess(written)) {
        MutableRef.set(state.hasFailed, false);
        return;
    }
    if (!MutableRef.getAndSet(state.hasFailed, true)) {
        process.stderr.write(`${target.file}: log record append failed, ${Formatter.format(written.failure)}\n`);
    }
};

const createWriter = <Message>(self: Logger.Logger<Message, string>, file: string, { size, age, backups }: RotatingFile) => {
    const target: Target = { file, directory: dirname(file), maxBytes: ByteSize.toBigInt(size), ageMs: Duration.toMillis(age), backups };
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
