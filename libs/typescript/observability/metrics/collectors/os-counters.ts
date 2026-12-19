import { DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE, NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT } from '@opentelemetry/semantic-conventions/incubating';
import { Array, ByteSize, Context, Effect, FileSystem, Iterable, Number, Option, type PlatformError, Predicate, Record, Schema, SchemaTransformation, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const UnsignedDigits = Schema.String.check(Schema.isPattern(/^\d+$/v));
const UnsignedNumber = UnsignedDigits.pipe(Schema.decodeTo(Schema.FiniteFromString));
const UnsignedBigInt = UnsignedDigits.pipe(Schema.decodeTo(Schema.BigIntFromString));
const UnsignedBytes = UnsignedBigInt.pipe(Schema.decodeTo(Schema.ByteSizeFromBigInt));
const UnsignedKibibytes = UnsignedBigInt.pipe(Schema.decodeTo(Schema.ByteSize, SchemaTransformation.transform({ decode: ByteSize.kibibytes, encode: (size) => ByteSize.toBigInt(size) / 1024n })));
const TrafficColumns = [UnsignedBytes, UnsignedNumber, UnsignedNumber, UnsignedNumber] as const;
const IgnoredColumns = [UnsignedDigits, UnsignedDigits, UnsignedDigits, UnsignedDigits] as const;
const decodeVmStat = Schema.decodeUnknownOption(
    Schema.Struct({ faults: UnsignedNumber, pageins: UnsignedNumber, pageouts: UnsignedNumber, swapins: UnsignedNumber, swapouts: UnsignedNumber }).pipe(Schema.encodeKeys({ faults: 'pgfault', pageins: 'pgpgin', pageouts: 'pgpgout', swapins: 'pswpin', swapouts: 'pswpout' })),
);
const decodeMemInfo = Schema.decodeUnknownOption(Schema.Struct({ available: Schema.optionalKey(UnsignedKibibytes) }).pipe(Schema.encodeKeys({ available: 'MemAvailable' })));
const decodeStatus = Schema.decodeUnknownOption(Schema.Struct({ threads: Schema.optionalKey(UnsignedNumber), virtual: Schema.optionalKey(UnsignedKibibytes) }).pipe(Schema.encodeKeys({ threads: 'Threads', virtual: 'VmSize' })));
const decodeDiskIo = Schema.decodeUnknownOption(Schema.Struct({ [DISK_IO_DIRECTION_VALUE_READ]: UnsignedBytes, [DISK_IO_DIRECTION_VALUE_WRITE]: UnsignedBytes }).pipe(Schema.encodeKeys({ [DISK_IO_DIRECTION_VALUE_READ]: 'read_bytes', [DISK_IO_DIRECTION_VALUE_WRITE]: 'write_bytes' })));
const decodeTraffic = Schema.decodeUnknownOption(Schema.Tuple([...TrafficColumns, ...IgnoredColumns, ...TrafficColumns, ...IgnoredColumns]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const ignoreMissing = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>): Effect.Effect<Option.Option<A>, PlatformError.PlatformError> => effect.pipe(Effect.asSome, Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));

const readProcFields = <A>(files: FileSystem.FileSystem, path: string, decode: (input: unknown) => Option.Option<A>): Effect.Effect<Option.Option<A>, PlatformError.PlatformError> =>
    ignoreMissing(files.readFileString(path)).pipe(
        Effect.map(
            Option.flatMap((content) =>
                decode(
                    Record.fromEntries(
                        Iterable.filter(
                            Iterable.map(String.linesIterator(content), (line) => line.trim().split(/:?\s+/v, 2)),
                            Predicate.isTupleOf(2),
                        ),
                    ),
                ),
            ),
        ),
    );

// --- [SERVICES] ------------------------------------------------------------------------

const make = FileSystem.FileSystem.useSync((files) => ({
    interfaces: ignoreMissing(files.readFileString('/proc/net/dev')).pipe(
        Effect.map(
            Option.match({
                onNone: Array.empty,
                onSome: (content) =>
                    Array.getSomes(
                        Iterable.map(String.linesIterator(content), (line) => {
                            const columns = line.split(':');
                            return Predicate.isTupleOf(2)(columns)
                                ? decodeTraffic(columns[1].trim().split(/\s+/v)).pipe(
                                      Option.map((row) => ({ name: columns[0].trim(), traffic: { [NETWORK_IO_DIRECTION_VALUE_RECEIVE]: { bytes: row[0], packets: row[1], errors: row[2], dropped: row[3] }, [NETWORK_IO_DIRECTION_VALUE_TRANSMIT]: { bytes: row[8], packets: row[9], errors: row[10], dropped: row[11] } } })),
                                  )
                                : Option.none();
                        }),
                    ),
            }),
        ),
    ),
    memory: Effect.all([readProcFields(files, '/proc/vmstat', decodeVmStat), readProcFields(files, '/proc/meminfo', decodeMemInfo)], { concurrency: 'unbounded' }).pipe(Effect.map(([paging, meminfo]) => ({ ...Option.getOrUndefined(meminfo), paging: Option.getOrUndefined(paging) }))),
    process: Effect.all([readProcFields(files, '/proc/self/status', decodeStatus), readProcFields(files, '/proc/self/io', decodeDiskIo), ignoreMissing(files.readDirectory('/proc/self/fd'))], { concurrency: 'unbounded' }).pipe(
        Effect.map(([status, disk, entries]) => ({
            ...Option.getOrUndefined(status),
            descriptors: entries.pipe(
                Option.map((list) => Number.max(0, list.length - 1)),
                Option.getOrUndefined,
            ),
            disk: Option.getOrUndefined(disk),
        })),
    ),
}));

class OsCounters extends Context.Service<
    OsCounters,
    {
        readonly interfaces?:
            | Effect.Effect<
                  readonly { readonly name: string; readonly traffic: Record.ReadonlyRecord<typeof NETWORK_IO_DIRECTION_VALUE_RECEIVE | typeof NETWORK_IO_DIRECTION_VALUE_TRANSMIT, { readonly bytes: ByteSize.ByteSize; readonly packets: number; readonly errors: number; readonly dropped: number }> }[],
                  PlatformError.PlatformError
              >
            | undefined;
        readonly memory?:
            | Effect.Effect<
                  { readonly used?: ByteSize.ByteSize | undefined; readonly available?: ByteSize.ByteSize | undefined; readonly paging?: { readonly faults: number; readonly pageins: number; readonly pageouts: number; readonly swapins: number; readonly swapouts: number } | undefined },
                  PlatformError.PlatformError
              >
            | undefined;
        readonly process?:
            | Effect.Effect<
                  { readonly threads?: number | undefined; readonly virtual?: ByteSize.ByteSize | undefined; readonly descriptors?: number | undefined; readonly disk?: Record.ReadonlyRecord<typeof DISK_IO_DIRECTION_VALUE_READ | typeof DISK_IO_DIRECTION_VALUE_WRITE, ByteSize.ByteSize> | undefined },
                  PlatformError.PlatformError
              >
            | undefined;
    }
>()('@rasm/metrics/collectors/os-counters/OsCounters', { make }) {
    static readonly resolve = (isLinux: boolean): Effect.Effect<Option.Option<OsCounters['Service']>> =>
        Effect.all([Effect.serviceOption(OsCounters), Effect.serviceOption(FileSystem.FileSystem)]).pipe(
            Effect.flatMap(([existing, files]) =>
                Option.match(existing, {
                    onSome: Effect.succeedSome,
                    onNone: () =>
                        (isLinux ? files : Option.none()).pipe(
                            Option.map((fs) => Effect.provideService(OsCounters.make, FileSystem.FileSystem, fs)),
                            Effect.transposeOption,
                        ),
                }),
            ),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { OsCounters };
