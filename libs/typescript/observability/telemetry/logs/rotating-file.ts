import { Array, ByteSize, Bytes, Console, DateTime, Duration, Effect, Equal, FileSystem, Formatter, Logger, Option, Path, Ref, Schema, SchemaTransformation, ScopedRef, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULTS = { size: ByteSize.mebibytes(8), age: Duration.days(1), backups: 7, batchWindow: Duration.millis(100) };

// --- [MODELS] --------------------------------------------------------------------------

const PositiveIntString = Schema.String.check(Schema.isPattern(/^[1-9][0-9]*$/u));
const PositiveIntFromString = PositiveIntString.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt())));
const PositiveByteSize = Schema.ByteSize.check(Schema.makeIsGreaterThan({ order: ByteSize.Order })(ByteSize.zero));
const PositiveDuration = Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true }));

class Policy extends Schema.Opaque<Policy>()(Schema.Struct({ size: PositiveByteSize, age: PositiveDuration, backups: Schema.Int.check(Schema.isGreaterThan(0)) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const same = (held: FileSystem.File.Info, info: FileSystem.File.Info) => info.dev === held.dev && Equal.equals(info.ino, held.ino);
const olderThan = (age: Duration.Duration) => Effect.map(DateTime.now, (now) => (date: Date) => DateTime.isLessThanOrEqualTo(DateTime.fromDateUnsafe(date), DateTime.subtractDuration(now, age)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const RotatingFile = {
    Size: Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.ByteSizeFromString, PositiveIntString.pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.decodeTo(Schema.ByteSizeFromBigInt))])), Schema.decodeTo(PositiveByteSize)),
    Age: Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.DurationFromString, Schema.DurationFromIsoString, PositiveIntFromString.pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.transform({ decode: Duration.seconds, encode: Duration.toSeconds })))])), Schema.decodeTo(PositiveDuration)),
    Backups: Schema.Trim.pipe(Schema.decodeTo(PositiveIntFromString)),
    toLogger: Effect.fnUntraced(function* <Message>(
        self: Logger.Logger<Message, string>,
        file: string,
        options?: {
            readonly size?: ByteSize.ByteSize | undefined;
            readonly age?: Duration.Duration | undefined;
            readonly backups?: number | undefined;
            readonly batchWindow?: Duration.Input | undefined;
        },
    ) {
        const [policy, files, path] = yield* Effect.all([Schema.decodeEffect(Policy)({ size: options?.size ?? DEFAULTS.size, age: options?.age ?? DEFAULTS.age, backups: options?.backups ?? DEFAULTS.backups }).pipe(Effect.orDie), FileSystem.FileSystem, Path.Path]);
        const handle = yield* ScopedRef.make(Option.none<{ readonly writer: FileSystem.File; readonly info: FileSystem.File.Info }>);
        const failed = Ref.makeUnsafe(false);
        const lock = `${file}.lock`;
        const slot = (index: number) => (index === 0 ? file : `${file}.${index}`);
        const stat = (target: string) =>
            files.stat(target).pipe(
                Effect.asSome,
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<FileSystem.File.Info>())),
            );
        const release = (held: FileSystem.File.Info) => files.remove(lock, { force: true }).pipe(Effect.when(stat(lock).pipe(Effect.map(Option.exists((info) => same(held, info))))), Effect.ignore);
        const claim = files.open(lock, { flag: 'wx', mode: 0o600 }).pipe(
            Effect.flatMap((created) => created.stat),
            Effect.scoped,
        );
        const acquire = claim.pipe(
            Effect.catchReason('PlatformError', 'AlreadyExists', () =>
                Effect.all([stat(lock), olderThan(Duration.seconds(30))]).pipe(
                    Effect.flatMap(([existing, stale]) =>
                        existing.pipe(
                            Option.filter((info) => Option.exists(info.mtime, stale)),
                            Option.map(release),
                            Effect.transposeOption,
                        ),
                    ),
                    Effect.andThen(claim),
                ),
            ),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'AlreadyExists', () => Effect.succeedNone),
        );
        return yield* Logger.batched(self, {
            window: options?.batchWindow ?? DEFAULTS.batchWindow,
            flush: Effect.fnUntraced(
                function* (lines: readonly string[]) {
                    const payload = yield* Stream.make(`${lines.join('\n')}\n`).pipe(Stream.encodeText, Stream.runCollect, Effect.map(Bytes.concat));
                    const expired = yield* olderThan(policy.age);
                    const due = (info: FileSystem.File.Info) =>
                        ByteSize.isGreaterThan(info.size, ByteSize.zero) && (ByteSize.isGreaterThan(ByteSize.sum(info.size, ByteSize.bytes(payload.byteLength)), policy.size) || Option.exists(Option.firstSomeOf([Option.filter(info.birthtime, (date) => date.getTime() > 0), info.mtime]), expired));
                    const current = yield* Effect.all([ScopedRef.get(handle), stat(file)]);
                    if (!Option.exists(Option.all(current), ([{ info }, active]) => same(info, active) && !due(active))) {
                        yield* ScopedRef.set(
                            handle,
                            Effect.gen(function* () {
                                yield* files.makeDirectory(path.dirname(file), { recursive: true, mode: 0o700 });
                                const owned = yield* Effect.acquireRelease(acquire, (held) => held.pipe(Option.map(release), Effect.transposeOption));
                                const shifting = Option.exists(yield* stat(file), due);
                                if (Option.isSome(owned)) {
                                    yield* Effect.forEach(
                                        Array.makeBy(shifting ? policy.backups + 1 : policy.backups, (step) => policy.backups - step),
                                        Effect.fnUntraced(function* (index) {
                                            const entry = yield* stat(slot(index));
                                            if (Option.isNone(entry)) {
                                                return;
                                            }
                                            if ((shifting && index === policy.backups) || (index > 0 && Option.exists(entry.value.mtime, expired))) {
                                                return yield* files.remove(slot(index), { force: true });
                                            }
                                            if (shifting) {
                                                yield* files.rename(slot(index), slot(index + 1));
                                            }
                                        }),
                                        { discard: true },
                                    );
                                }
                            }).pipe(
                                Effect.scoped,
                                Effect.andThen(files.open(file, { flag: 'a', mode: 0o600 })),
                                Effect.flatMap((writer) => Effect.map(writer.stat, (info) => Option.some({ writer, info }))),
                            ),
                        );
                    }
                    yield* ScopedRef.get(handle).pipe(Effect.map(Option.map(({ writer }) => writer.writeAll(payload))), Effect.flatMap(Effect.transposeOption));
                    yield* Ref.set(failed, false);
                },
                Effect.catch((error) =>
                    ScopedRef.set(handle, Effect.succeedNone).pipe(
                        Effect.andThen(Ref.getAndSet(failed, true)),
                        Effect.flatMap((reported) => (reported ? Effect.void : Console.error(`${file}: log record append failed, ${Formatter.format(error)}`))),
                        Effect.asVoid,
                    ),
                ),
            ),
        });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RotatingFile };
