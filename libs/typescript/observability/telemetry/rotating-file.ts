import { Buffer } from 'node:buffer';
import { closeSync, constants, fstatSync, mkdirSync, openSync, renameSync, rmSync, type Stats, statSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import process from 'node:process';
import { Array, Duration, Effect, Formatter, Logger, MutableRef, Option, Result, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));

class RotatingFile extends Schema.Class<RotatingFile, { readonly brand: unique symbol }>('RotatingFile')({
    size: PositiveInt.pipe(Schema.withConstructorDefault(Effect.succeed(8 << 20))),
    age: PositiveInt.pipe(Schema.withConstructorDefault(Effect.succeed(86_400))),
    backups: PositiveInt.pipe(Schema.withConstructorDefault(Effect.succeed(7))),
}) {
    toLogger<Message>(self: Logger.Logger<Message, string>, file: string) {
        return Effect.sync(() => createWriter(self, file, this)).pipe(
            Effect.acquireDisposable,
            Effect.map(({ log }) => Logger.make(log)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSameFile = (stat: Stats | undefined, target: { readonly dev: number; readonly ino: number }): stat is Stats => stat !== undefined && stat.dev === target.dev && stat.ino === target.ino;

const createWriter = <Message>(self: Logger.Logger<Message, string>, file: string, { size, age, backups }: RotatingFile) => {
    const writer = MutableRef.make<Option.Option<{ readonly fd: number; readonly dev: number; readonly ino: number }>>(Option.none());
    const hasFailed = MutableRef.make(false);
    const directory = dirname(file);
    const ageMs = Duration.toMillis(Duration.seconds(age));
    const backupPath = (index: number) => (index === 0 ? file : `${file}.${index}`);
    const open = (flags = 0) => {
        mkdirSync(directory, { recursive: true, mode: 0o700 });
        using cleanup = new DisposableStack();
        const fd = cleanup.adopt(openSync(file, constants.O_WRONLY | constants.O_APPEND | constants.O_CREAT | flags, 0o600), closeSync);
        const stat = fstatSync(fd);
        cleanup.move();
        return { fd, stat };
    };
    const isRotationDue = (stat: Stats, bytes: number, expiry: number) => stat.size > 0 && (stat.size + bytes > size || (stat.birthtimeMs > 0 && stat.birthtimeMs <= expiry));
    const rotate = (bytes: number, expiry: number) => {
        const lock = process.platform === 'darwin' ? 0x20 : 0;
        using held = new DisposableStack();
        const locked = held.adopt(open(lock), ({ fd }) => closeSync(fd));
        if (!isSameFile(statSync(file, { throwIfNoEntry: false }), locked.stat)) {
            held.dispose();
            return open();
        }
        const shifting = isRotationDue(locked.stat, bytes, expiry);
        for (const index of Array.makeBy(shifting ? backups + 1 : backups, (step) => backups - step)) {
            const path = backupPath(index);
            const stat = statSync(path, { throwIfNoEntry: false });
            if (stat !== undefined && ((shifting && index === backups) || stat.mtimeMs <= expiry)) {
                rmSync(path, { force: true });
            } else if (stat !== undefined && shifting) {
                renameSync(path, backupPath(index + 1));
            }
        }
        held.dispose();
        return open();
    };
    const acquire = (bytes: number, expiry: number) => {
        const previous = MutableRef.get(writer);
        if (Option.isNone(previous)) {
            return rotate(bytes, expiry);
        }
        const found = statSync(file, { throwIfNoEntry: false });
        const reused = isSameFile(found, previous.value);
        if (reused && !isRotationDue(found, bytes, expiry)) {
            return { fd: previous.value.fd, stat: found };
        }
        MutableRef.set(writer, Option.none());
        closeSync(previous.value.fd);
        if (reused) {
            return rotate(bytes, expiry);
        }
        const opened = open();
        if (!isRotationDue(opened.stat, bytes, expiry)) {
            return opened;
        }
        closeSync(opened.fd);
        return rotate(bytes, expiry);
    };
    return {
        [Symbol.dispose]: () => {
            const held = MutableRef.getAndSet(writer, Option.none());
            if (Option.isSome(held)) {
                closeSync(held.value.fd);
            }
        },
        log: (entry: Logger.Options<Message>) => {
            const written = Result.try(() => {
                const payload = Buffer.from(`${self.log(entry)}\n`);
                const current = acquire(payload.byteLength, entry.date.getTime() - ageMs);
                MutableRef.set(writer, Option.some({ fd: current.fd, dev: current.stat.dev, ino: current.stat.ino }));
                writeFileSync(current.fd, payload);
            });
            if (Result.isSuccess(written)) {
                MutableRef.set(hasFailed, false);
                return;
            }
            if (!MutableRef.getAndSet(hasFailed, true)) {
                process.stderr.write(`${file}: log record append failed, ${Formatter.format(written.failure)}\n`);
            }
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RotatingFile };
