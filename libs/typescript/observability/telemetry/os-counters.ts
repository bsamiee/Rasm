import { Array, ByteSize, Context, Effect, FileSystem, Function, Layer, Option, type PlatformError, Record, Result, Schema, SchemaTransformation, Tuple } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIELD = /^\s*(?<key>[^:\s]+):?\s+(?<value>\S+)/u;
const INTERFACE = /^(?<name>.+):(?<counters>.*)$/u;

// --- [MODELS] --------------------------------------------------------------------------

const UnsignedDigits = Schema.String.check(Schema.isPattern(/^[0-9]+$/u));
const UnsignedNumber = UnsignedDigits.pipe(Schema.decodeTo(Schema.FiniteFromString));
const UnsignedBigInt = UnsignedDigits.pipe(Schema.decodeTo(Schema.BigIntFromString));
const UnsignedBytes = UnsignedBigInt.pipe(Schema.decodeTo(Schema.ByteSizeFromBigInt));
const UnsignedKibibytes = UnsignedBigInt.pipe(
    Schema.decodeTo(
        Schema.ByteSize,
        SchemaTransformation.transform({
            decode: ByteSize.kibibytes,
            encode: (size) => ByteSize.toBigInt(size) / 1024n,
        }),
    ),
);
const TrafficColumns = [UnsignedBytes, UnsignedNumber, UnsignedNumber, UnsignedNumber] as const;
const IgnoredColumns = [UnsignedDigits, UnsignedDigits, UnsignedDigits, UnsignedDigits] as const;

class ProcMemInfo extends Schema.Opaque<ProcMemInfo>()(
    Schema.Struct({
        total: UnsignedKibibytes,
        available: UnsignedKibibytes,
    }).pipe(Schema.encodeKeys({ total: 'MemTotal', available: 'MemAvailable' })),
) {}

class ProcVmStat extends Schema.Opaque<ProcVmStat>()(
    Schema.Struct({
        faults: UnsignedNumber,
        pageins: UnsignedNumber,
        pageouts: UnsignedNumber,
        swapins: UnsignedNumber,
        swapouts: UnsignedNumber,
    }).pipe(Schema.encodeKeys({ faults: 'pgfault', pageins: 'pgpgin', pageouts: 'pgpgout', swapins: 'pswpin', swapouts: 'pswpout' })),
) {}

class ProcStatus extends Schema.Opaque<ProcStatus>()(
    Schema.Struct({
        threads: Schema.optionalKey(UnsignedNumber),
        virtual: Schema.optionalKey(UnsignedKibibytes),
    }).pipe(Schema.encodeKeys({ threads: 'Threads', virtual: 'VmSize' })),
) {}

class ProcDiskIo extends Schema.Opaque<ProcDiskIo>()(
    Schema.Struct({
        read: UnsignedBytes,
        write: UnsignedBytes,
    }).pipe(Schema.encodeKeys({ read: 'read_bytes', write: 'write_bytes' })),
) {}

const ProcNetRow = Schema.Tuple([...TrafficColumns, ...IgnoredColumns, ...TrafficColumns, ...IgnoredColumns]);
const ProcField = Schema.Struct({ key: Schema.String, value: Schema.String });
const ProcInterface = Schema.Struct({ name: Schema.Trim.check(Schema.isNonEmpty()), counters: Schema.Trim });

// --- [SERVICES] ------------------------------------------------------------------------

class OsCounters extends Context.Service<
    OsCounters,
    {
        readonly interfaces?: Effect.Effect<readonly { readonly name: string; readonly traffic: Record.ReadonlyRecord<'receive' | 'transmit', { readonly bytes: ByteSize.ByteSize; readonly packets: number; readonly errors: number; readonly dropped: number }> }[], PlatformError.PlatformError> | undefined;
        readonly memory?: Effect.Effect<{ readonly used?: ByteSize.ByteSize | undefined; readonly paging?: { readonly faults: number; readonly pageins: number; readonly pageouts: number; readonly swapins: number; readonly swapouts: number } | undefined }, PlatformError.PlatformError> | undefined;
        readonly process?: Effect.Effect<{ readonly threads?: number | undefined; readonly virtual?: ByteSize.ByteSize | undefined; readonly descriptors?: number | undefined; readonly disk?: Record.ReadonlyRecord<'read' | 'write', ByteSize.ByteSize> | undefined }, PlatformError.PlatformError> | undefined;
    }
>()('@rasm/telemetry/os-counters/OsCounters') {
    static readonly linux = Layer.effect(
        OsCounters,
        FileSystem.FileSystem.useSync((files) => ({
            interfaces: ignoreMissing(files.readFileString('/proc/net/dev')).pipe(Effect.map(Option.match({ onNone: Array.empty, onSome: parseProcNetDev }))),
            memory: readLinuxMemory(files),
            process: readLinuxProcess(files),
        })),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ignoreMissing = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>): Effect.Effect<Option.Option<A>, PlatformError.PlatformError> => effect.pipe(Effect.asSome, Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));

const readProcFields = <A>(files: FileSystem.FileSystem, path: string, schema: Schema.Decoder<A>) =>
    ignoreMissing(files.readFileString(path)).pipe(Effect.map(Option.flatMap((content) => Schema.decodeOption(schema)(Record.fromEntries(Array.filterMap(content.split('\n'), (line) => Schema.decodeUnknownResult(ProcField)(FIELD.exec(line)?.groups).pipe(Result.map(({ key, value }) => Tuple.make(key, value)))))))));

const parseProcNetDev = (table: string) =>
    Array.filterMap(table.split('\n'), (line) =>
        Schema.decodeUnknownResult(ProcInterface)(INTERFACE.exec(line)?.groups).pipe(
            Result.flatMap(({ name, counters }) =>
                Schema.decodeUnknownResult(ProcNetRow)(counters.split(/\s+/u)).pipe(
                    Result.map((row) => ({
                        name,
                        traffic: {
                            receive: { bytes: row[0], packets: row[1], errors: row[2], dropped: row[3] },
                            transmit: { bytes: row[8], packets: row[9], errors: row[10], dropped: row[11] },
                        },
                    })),
                ),
            ),
        ),
    );

const readLinuxMemory = Effect.fnUntraced(function* (files: FileSystem.FileSystem) {
    const [mem, paging] = yield* Effect.all([readProcFields(files, '/proc/meminfo', ProcMemInfo), readProcFields(files, '/proc/vmstat', ProcVmStat)], { concurrency: 'unbounded' });
    return {
        ...mem.pipe(
            Option.map(({ total, available }) => Option.getOrElse(ByteSize.subtract(total, available), Function.constant(ByteSize.zero))),
            Option.bindTo('used'),
            Option.getOrUndefined,
        ),
        ...paging.pipe(Option.bindTo('paging'), Option.getOrUndefined),
    };
});

const readLinuxProcess = Effect.fnUntraced(function* (files: FileSystem.FileSystem) {
    const [status, disk, entries] = yield* Effect.all([readProcFields(files, '/proc/self/status', ProcStatus), readProcFields(files, '/proc/self/io', ProcDiskIo), ignoreMissing(files.readDirectory('/proc/self/fd'))], { concurrency: 'unbounded' });
    return {
        ...Option.getOrUndefined(status),
        ...entries.pipe(
            Option.map((list) => Math.max(0, list.length - 1)),
            Option.bindTo('descriptors'),
            Option.getOrUndefined,
        ),
        ...disk.pipe(Option.bindTo('disk'), Option.getOrUndefined),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { OsCounters };
