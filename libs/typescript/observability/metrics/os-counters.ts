import { DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE, NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT } from '@opentelemetry/semantic-conventions/incubating';
import { Array, ByteSize, Context, Effect, FileSystem, Number, Option, type PlatformError, Predicate, Record, Result, Schema, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Digits = Schema.String.check(Schema.isPattern(/^\d+$/v));
const Count = Digits.pipe(Schema.decodeTo(Schema.FiniteFromString));
const Size = Digits.pipe(Schema.decodeTo(Schema.BigIntFromString));
const Bytes = Size.pipe(Schema.decodeTo(Schema.ByteSizeFromBigInt));
const columns = [Bytes, Count, Count, Count, Digits, Digits, Digits, Digits] as const;
const traffic = Schema.decodeUnknownResult(Schema.Tuple([Schema.NonEmptyString, ...columns, ...columns]));
const Memory = Schema.Struct({ MemAvailable: Size });
const Status = Schema.Struct({ Threads: Schema.optionalKey(Count), VmSize: Schema.optionalKey(Size) });
const Paging = Schema.Struct({ faults: Count, pageins: Count, pageouts: Count, swapins: Count, swapouts: Count }).pipe(Schema.encodeKeys({ faults: 'pgfault', pageins: 'pgpgin', pageouts: 'pgpgout', swapins: 'pswpin', swapouts: 'pswpout' }));
const Disk = Schema.Struct({ [DISK_IO_DIRECTION_VALUE_READ]: Bytes, [DISK_IO_DIRECTION_VALUE_WRITE]: Bytes }).pipe(Schema.encodeKeys({ [DISK_IO_DIRECTION_VALUE_READ]: 'read_bytes', [DISK_IO_DIRECTION_VALUE_WRITE]: 'write_bytes' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>): Effect.Effect<Option.Option<A>, PlatformError.PlatformError> => effect.pipe(Effect.asSome, Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));
const network = (content: string) =>
    Array.filterMap(String.linesIterator(content), (line) =>
        traffic(line.trim().split(/:\s*|\s+/v)).pipe(
            Result.map((row) => ({ name: row[0], traffic: { [NETWORK_IO_DIRECTION_VALUE_RECEIVE]: { bytes: row[1], packets: row[2], errors: row[3], dropped: row[4] }, [NETWORK_IO_DIRECTION_VALUE_TRANSMIT]: { bytes: row[9], packets: row[10], errors: row[11], dropped: row[12] } } })),
        ),
    );

// --- [SERVICES] ------------------------------------------------------------------------

const make = FileSystem.FileSystem.useSync((files) => {
    const proc = <S extends Schema.ConstraintDecoder<unknown>>(path: string, schema: S) =>
        read(files.readFileString(path)).pipe(
            Effect.map(
                Option.map((content) =>
                    Record.fromEntries(
                        Array.filter(
                            Array.fromIterable(String.linesIterator(content)).map((line) => line.trim().split(/:?\s+/v, 2)),
                            Predicate.isTupleOf(2),
                        ),
                    ),
                ),
            ),
            Effect.map(Option.flatMap(Schema.decodeUnknownOption(schema))),
            Effect.map(Option.getOrUndefined),
        );
    return {
        interfaces: read(files.readFileString('/proc/net/dev')).pipe(Effect.map(Option.match({ onNone: Array.empty, onSome: network }))),
        memory: Effect.all([proc('/proc/vmstat', Paging), proc('/proc/meminfo', Memory)], { concurrency: 'unbounded' }).pipe(Effect.map(([paging, info]) => ({ paging, ...(info && { available: ByteSize.kibibytes(info.MemAvailable) }) }))),
        process: Effect.all([proc('/proc/self/status', Status), proc('/proc/self/io', Disk), read(files.readDirectory('/proc/self/fd'))], { concurrency: 'unbounded' }).pipe(
            Effect.map(([status, disk, entries]) => ({
                ...(status?.Threads !== undefined && { threads: status.Threads }),
                ...(status?.VmSize !== undefined && { virtual: ByteSize.kibibytes(status.VmSize) }),
                descriptors: entries.pipe(
                    Option.map((list) => Number.max(0, list.length - 1)),
                    Option.getOrUndefined,
                ),
                disk,
            })),
        ),
    };
});

class OsCounters extends Context.Service<
    OsCounters,
    {
        readonly interfaces: Effect.Effect<readonly ReturnType<typeof network>[number][], PlatformError.PlatformError>;
        readonly memory: Effect.Effect<{ readonly used?: ByteSize.ByteSize; readonly available?: ByteSize.ByteSize; readonly paging?: typeof Paging.Type | undefined }, PlatformError.PlatformError>;
        readonly process: Effect.Effect<{ readonly threads?: number; readonly virtual?: ByteSize.ByteSize; readonly descriptors?: number | undefined; readonly disk?: typeof Disk.Type | undefined }, PlatformError.PlatformError>;
    }
>()('@rasm/metrics/os-counters/OsCounters', { make }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { OsCounters };
