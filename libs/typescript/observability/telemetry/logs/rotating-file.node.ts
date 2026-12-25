import { appendFileSync, mkdirSync, renameSync, rmSync, statSync } from 'node:fs';
import { dirname } from 'node:path';
import process from 'node:process';
import { DatabaseSync } from 'node:sqlite';
import { systemError } from '@rasm/process/system-error';
import { Array, ByteSize, Clock, Console, Duration, Effect, Exit, Formatter, Logger, MutableRef, Option, type PlatformError, Schema, SchemaTransformation, Scope } from 'effect';
import { LogFile } from '#/logs/log-file';

// --- [VALUES] --------------------------------------------------------------------------

const NEWLINE = 0x0a;
const SQLITE_BUSY = 5;

// --- [TYPES] ---------------------------------------------------------------------------

const PositiveIntString = Schema.String.check(Schema.isPattern(/^[1-9]\d*$/v));
const PositiveIntFromString = PositiveIntString.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt())));
const PositiveByteSize = Schema.ByteSize.check(Schema.makeIsGreaterThan({ order: ByteSize.Order })(ByteSize.zero));
const PositiveDuration = Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true }));

const Policy = Schema.Struct({ size: PositiveByteSize, age: PositiveDuration, backups: Schema.Int.check(Schema.isGreaterThan(0)) });
const isBusy = Schema.is(Schema.Struct({ errcode: Schema.Literal(SQLITE_BUSY) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePolicy = Schema.decodeEffect(Policy);

const RotatingFile = {
    Size: Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.ByteSizeFromString, PositiveIntString.pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.decodeTo(Schema.ByteSizeFromBigInt))])), Schema.decodeTo(PositiveByteSize)),
    Age: Schema.Trim.pipe(Schema.decodeTo(Schema.Union([Schema.DurationFromString, Schema.DurationFromIsoString, PositiveIntFromString.pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.transform({ decode: Duration.seconds, encode: Duration.toSeconds })))])), Schema.decodeTo(PositiveDuration)),
    Backups: Schema.Trim.pipe(Schema.decodeTo(PositiveIntFromString)),
    toLogger: Effect.fnUntraced(function* <Message>(
        self: Logger.Logger<Message, string>,
        file: string,
        { size = ByteSize.mebibytes(8), age = Duration.days(1), backups = 7, batchWindow = '100 millis' }: { readonly size?: ByteSize.ByteSize | undefined; readonly age?: Duration.Duration | undefined; readonly backups?: number | undefined; readonly batchWindow?: Duration.Input | undefined } = {},
    ) {
        const policy = yield* Effect.orDie(decodePolicy({ size, age, backups }));
        const [services, batch] = yield* Effect.all([Effect.context<never>(), Effect.acquireRelease(Scope.make(), Scope.close)]);
        const limit = Option.getOrElse(ByteSize.toNumber(policy.size), () => Number.POSITIVE_INFINITY);
        const lifetime = Duration.toMillis(policy.age);
        const isFailing = MutableRef.make(false);
        const attempt = <A>(method: string, run: () => A) => Effect.try({ try: run, catch: (cause) => systemError({ module: 'RotatingFile', method, pathOrDescriptor: file, code: isBusy(cause) ? 'EBUSY' : undefined })(cause) });
        const report = Effect.matchEffect({ onSuccess: () => Effect.sync(() => MutableRef.set(isFailing, false)), onFailure: (error) => (MutableRef.getAndSet(isFailing, true) ? Effect.void : Console.error(`${file}: log record append failed, ${Formatter.format(error)}`)) });
        const oldestFirst = (youngest: number) => attempt('stat', () => Array.makeBy(policy.backups + 1 - youngest, (step) => policy.backups - step).flatMap((index) => Array.fromNullishOr(statSync(LogFile.backup(file, index), { bigint: true, throwIfNoEntry: false })).map((info) => ({ index, info }))));
        const exclusively = <A>(run: Effect.Effect<A, PlatformError.PlatformError>) =>
            Effect.acquireDisposable(attempt('lock', () => new DatabaseSync(`${file}.lock`, { timeout: 0 }))).pipe(
                Effect.tap((lock) => attempt('lock', () => lock.exec('BEGIN EXCLUSIVE'))),
                Effect.andThen(run),
                Effect.scoped,
                Effect.catchReason('PlatformError', 'Busy', () => Effect.void),
            );
        const findExpired = (now: number) =>
            Effect.map(
                oldestFirst(1),
                Array.filter(({ info }) => now - Number(info.mtimeMs) >= lifetime),
            );
        const expire = (now: number) => Effect.flatMap(findExpired(now), (expired) => attempt('expire', () => expired.forEach(({ index }) => rmSync(LogFile.backup(file, index), { force: true }))));
        const rotate = oldestFirst(0).pipe(Effect.flatMap((existing) => attempt('rotate', () => existing.forEach(({ index }) => (index === policy.backups ? rmSync(LogFile.backup(file, index), { force: true }) : renameSync(LogFile.backup(file, index), LogFile.backup(file, index + 1)))))));
        const append = Effect.fnUntraced(function* (records: Uint8Array) {
            const now = yield* Clock.currentTimeMillis;
            const isDue = attempt('stat', () => Array.fromNullishOr(statSync(file, { bigint: true, throwIfNoEntry: false })).some((info) => info.size > 0n && (Number(info.size) + records.byteLength > limit || now - Number(info.birthtimeMs || info.mtimeMs) >= lifetime)));
            yield* attempt('makeDirectory', () => mkdirSync(dirname(file), { recursive: true, mode: 0o700 }));
            yield* Effect.andThen(expire(now), rotate).pipe(Effect.when(isDue), exclusively, Effect.when(isDue));
            yield* attempt('append', () => appendFileSync(file, records, { mode: 0o600 }));
        });
        const drain = () => Effect.runSyncWith(services)(Scope.close(batch, Exit.void));
        yield* Effect.acquireRelease(
            Effect.sync(() => process.on('exit', drain)),
            () => Effect.sync(() => process.removeListener('exit', drain)),
        );
        yield* Effect.flatMap(Clock.currentTimeMillis, (now) => exclusively(expire(now)).pipe(Effect.when(Effect.map(findExpired(now), Array.isReadonlyArrayNonEmpty)))).pipe(report);
        return yield* Logger.batched(self, {
            window: batchWindow,
            flush: (lines) =>
                Effect.forEach(
                    Array.unfold(new TextEncoder().encode(`${lines.join('\n')}\n`), (rest) => {
                        const lastNewline = rest.lastIndexOf(NEWLINE, limit - 1);
                        const end = (lastNewline === -1 ? rest.indexOf(NEWLINE) : lastNewline) + 1;
                        return end === 0 ? Option.none() : Option.some([rest.subarray(0, end), rest.subarray(end)] as const);
                    }),
                    append,
                    { discard: true },
                ).pipe(report),
        }).pipe(Scope.provide(batch));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RotatingFile };
