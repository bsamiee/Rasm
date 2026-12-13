import { DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE, NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT } from '@opentelemetry/semantic-conventions/incubating';
import { Array, ByteSize, Context, Effect, FileSystem, Function, Layer, Option, type PlatformError, Predicate, Record, Result, Schema, SchemaTransformation, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const UnsignedDigits = Schema.String.check(Schema.isPattern(/^[0-9]+$/u));
const UnsignedNumber = UnsignedDigits.pipe(Schema.decodeTo(Schema.FiniteFromString));
const UnsignedBigInt = UnsignedDigits.pipe(Schema.decodeTo(Schema.BigIntFromString));
const UnsignedBytes = UnsignedBigInt.pipe(Schema.decodeTo(Schema.ByteSizeFromBigInt));
const TrafficColumns = [UnsignedBytes, UnsignedNumber, UnsignedNumber, UnsignedNumber] as const;
const IgnoredColumns = [UnsignedDigits, UnsignedDigits, UnsignedDigits, UnsignedDigits] as const;
const ProcVmStat = Schema.Struct({ faults: UnsignedNumber, pageins: UnsignedNumber, pageouts: UnsignedNumber, swapins: UnsignedNumber, swapouts: UnsignedNumber }).pipe(Schema.encodeKeys({ faults: 'pgfault', pageins: 'pgpgin', pageouts: 'pgpgout', swapins: 'pswpin', swapouts: 'pswpout' }));
const ProcStatus = Schema.Struct({
    threads: Schema.optionalKey(UnsignedNumber),
    virtual: Schema.optionalKey(UnsignedBigInt.pipe(Schema.decodeTo(Schema.ByteSize, SchemaTransformation.transform({ decode: ByteSize.kibibytes, encode: (size) => ByteSize.toBigInt(size) / 1024n })))),
}).pipe(Schema.encodeKeys({ threads: 'Threads', virtual: 'VmSize' }));
const ProcDiskIo = Schema.Struct({ [DISK_IO_DIRECTION_VALUE_READ]: UnsignedBytes, [DISK_IO_DIRECTION_VALUE_WRITE]: UnsignedBytes }).pipe(Schema.encodeKeys({ [DISK_IO_DIRECTION_VALUE_READ]: 'read_bytes', [DISK_IO_DIRECTION_VALUE_WRITE]: 'write_bytes' }));
const decodeTraffic = Schema.decodeUnknownResult(Schema.Tuple([...TrafficColumns, ...IgnoredColumns, ...TrafficColumns, ...IgnoredColumns]));

// --- [SERVICES] ------------------------------------------------------------------------

class OsCounters extends Context.Service<
    OsCounters,
    {
        readonly interfaces?:
            | Effect.Effect<
                  readonly { readonly name: string; readonly traffic: Record.ReadonlyRecord<typeof NETWORK_IO_DIRECTION_VALUE_RECEIVE | typeof NETWORK_IO_DIRECTION_VALUE_TRANSMIT, { readonly bytes: ByteSize.ByteSize; readonly packets: number; readonly errors: number; readonly dropped: number }> }[],
                  PlatformError.PlatformError
              >
            | undefined;
        readonly memory?: Effect.Effect<{ readonly used?: ByteSize.ByteSize | undefined; readonly paging?: { readonly faults: number; readonly pageins: number; readonly pageouts: number; readonly swapins: number; readonly swapouts: number } | undefined }, PlatformError.PlatformError> | undefined;
        readonly process?:
            | Effect.Effect<
                  { readonly threads?: number | undefined; readonly virtual?: ByteSize.ByteSize | undefined; readonly descriptors?: number | undefined; readonly disk?: Record.ReadonlyRecord<typeof DISK_IO_DIRECTION_VALUE_READ | typeof DISK_IO_DIRECTION_VALUE_WRITE, ByteSize.ByteSize> | undefined },
                  PlatformError.PlatformError
              >
            | undefined;
    }
>()('@rasm/telemetry/metrics/os-counters/OsCounters') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ignoreMissing = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>): Effect.Effect<Option.Option<A>, PlatformError.PlatformError> => effect.pipe(Effect.asSome, Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));

const readProcFields = <A>(files: FileSystem.FileSystem, path: string, schema: Schema.Decoder<A>) =>
    ignoreMissing(files.readFileString(path)).pipe(
        Effect.map(
            Option.flatMap((content) =>
                Schema.decodeOption(schema)(
                    Record.fromEntries(
                        content
                            .split('\n')
                            .map((line) => line.trim().split(/:?\s+/u, 2))
                            .filter(Predicate.isTupleOf(2)),
                    ),
                ),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const linuxCountersLayer = Layer.effect(
    OsCounters,
    FileSystem.FileSystem.useSync((files) => ({
        interfaces: ignoreMissing(files.readFileString('/proc/net/dev')).pipe(
            Effect.map(Function.flow(Option.toArray, Array.flatMap(String.split('\n')), Array.map(String.split(':')), Array.filter(Predicate.isTupleOf(2)))),
            Effect.map(
                Array.filterMap(([name, counters]) =>
                    decodeTraffic(counters.trim().split(/\s+/u)).pipe(
                        Result.map((row) => ({ name: name.trim(), traffic: { [NETWORK_IO_DIRECTION_VALUE_RECEIVE]: { bytes: row[0], packets: row[1], errors: row[2], dropped: row[3] }, [NETWORK_IO_DIRECTION_VALUE_TRANSMIT]: { bytes: row[8], packets: row[9], errors: row[10], dropped: row[11] } } })),
                    ),
                ),
            ),
        ),
        memory: readProcFields(files, '/proc/vmstat', ProcVmStat).pipe(Effect.map((paging) => ({ paging: Option.getOrUndefined(paging) }))),
        process: Effect.all([readProcFields(files, '/proc/self/status', ProcStatus), readProcFields(files, '/proc/self/io', ProcDiskIo), ignoreMissing(files.readDirectory('/proc/self/fd'))], { concurrency: 'unbounded' }).pipe(
            Effect.map(([status, disk, entries]) => ({
                ...Option.getOrUndefined(status),
                descriptors: entries.pipe(
                    Option.map((list) => Math.max(0, list.length - 1)),
                    Option.getOrUndefined,
                ),
                disk: Option.getOrUndefined(disk),
            })),
        ),
    })),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { OsCounters, linuxCountersLayer };
