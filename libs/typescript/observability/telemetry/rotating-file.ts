import { dirname } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { Array, ByteSize, Console, DateTime, Duration, Effect, Equal, FileSystem, Formatter, Logger, Option, Predicate, Ref, Schedule, Schema, SchemaTransformation, ScopedRef } from 'effect';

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const same = (held: FileSystem.File.Info, info: FileSystem.File.Info) => info.dev === held.dev && Equal.equals(info.ino, held.ino);
const olderThan = (age: Duration.Duration) => Effect.map(DateTime.now, (now) => (date: Date) => DateTime.isLessThanOrEqualTo(DateTime.fromDateUnsafe(date), DateTime.subtractDuration(now, age)));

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
    const policy = yield* Schema.decodeEffect(Policy)({ size: options?.size ?? DEFAULTS.size, age: options?.age ?? DEFAULTS.age, backups: options?.backups ?? DEFAULTS.backups }).pipe(Effect.orDie);
    const files = yield* FileSystem.FileSystem;
    const handle = yield* ScopedRef.make(Option.none<{ readonly writer: FileSystem.File; readonly info: FileSystem.File.Info }>);
    const failed = Ref.makeUnsafe(false);
    const encoder = new TextEncoder();
    const lock = `${file}.lock`;
    const slot = (index: number) => (index === 0 ? file : `${file}.${index}`);
    const stat = (path: string) =>
        files.stat(path).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<FileSystem.File.Info>())),
        );
    const release = (held: FileSystem.File.Info) => files.remove(lock, { force: true }).pipe(Effect.when(stat(lock).pipe(Effect.map(Option.exists((info) => same(held, info))))), Effect.ignore);
    return yield* Logger.batched(self, {
        window: options?.batchWindow ?? DEFAULTS.batchWindow,
        flush: Effect.fnUntraced(
            function* (lines: readonly string[]) {
                const payload = encoder.encode(`${lines.join('\n')}\n`);
                const expired = yield* olderThan(policy.age);
                const due = (info: FileSystem.File.Info) =>
                    ByteSize.isGreaterThan(info.size, ByteSize.zero) && (ByteSize.isGreaterThan(ByteSize.sum(info.size, ByteSize.bytes(payload.byteLength)), policy.size) || Option.exists(Option.firstSomeOf([Option.filter(info.birthtime, (date) => date.getTime() > 0), info.mtime]), expired));
                const current = yield* Effect.all([ScopedRef.get(handle), stat(file)]);
                yield* ScopedRef.set(
                    handle,
                    Effect.gen(function* () {
                        yield* files.makeDirectory(dirname(file), { recursive: true, mode: 0o700 });
                        yield* Effect.acquireRelease(
                            files.open(lock, { flag: 'wx', mode: 0o600 }).pipe(
                                Effect.flatMap((created) => created.stat),
                                Effect.scoped,
                                Effect.catchReason('PlatformError', 'AlreadyExists', (_reason, error) =>
                                    Effect.all([stat(lock), olderThan(LOCK.staleAge)]).pipe(
                                        Effect.flatMap(([existing, stale]) =>
                                            existing.pipe(
                                                Option.filter((info) => Option.exists(info.mtime, stale)),
                                                Option.map(release),
                                                Effect.transposeOption,
                                            ),
                                        ),
                                        Effect.andThen(error),
                                    ),
                                ),
                                Effect.retry({ while: (error) => Predicate.isTagged(error.reason, 'AlreadyExists'), times: LOCK.attempts - 1, schedule: Schedule.spaced(LOCK.retryWait) }),
                            ),
                            release,
                        );
                        const shifting = Option.exists(yield* stat(file), due);
                        yield* Effect.forEach(
                            Array.makeBy(shifting ? policy.backups + 1 : policy.backups, (step) => policy.backups - step),
                            (index) =>
                                stat(slot(index)).pipe(
                                    Effect.map(Option.map((entry) => ((shifting && index === policy.backups) || Option.exists(entry.mtime, expired) ? files.remove(slot(index), { force: true }) : files.rename(slot(index), slot(index + 1)).pipe(Effect.when(Effect.succeed(shifting)))))),
                                    Effect.flatMap(Effect.transposeOption),
                                ),
                            { discard: true },
                        );
                    }).pipe(
                        Effect.scoped,
                        Effect.andThen(files.open(file, { flag: 'a', mode: 0o600 })),
                        Effect.flatMap((writer) => Effect.map(writer.stat, (info) => Option.some({ writer, info }))),
                    ),
                ).pipe(Effect.when(Effect.succeed(!Option.exists(Option.all(current), ([{ info }, active]) => same(info, active) && !due(active)))));
                yield* ScopedRef.get(handle).pipe(Effect.map(Option.map(({ writer }) => writer.writeAll(payload))), Effect.flatMap(Effect.transposeOption));
                yield* Ref.set(failed, false);
            },
            Effect.catch((error) =>
                ScopedRef.set(handle, Effect.succeedNone).pipe(
                    Effect.andThen(Ref.getAndSet(failed, true)),
                    Effect.flatMap((reported) => Console.error(`${file}: log record append failed, ${Formatter.format(error)}`).pipe(Effect.when(Effect.succeed(!reported)))),
                    Effect.asVoid,
                ),
            ),
        ),
    });
}, Effect.provide(layer));

const RotatingFile = { Size, Age, Backups, toLogger } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RotatingFile };
