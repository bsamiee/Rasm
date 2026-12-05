import { Array, ByteSize, Context, Effect, FileSystem, Function, Layer, Option, type PlatformError, Record, Result, Schema, SchemaTransformation, Tuple } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLON_FIELD = /^\s*(?<key>[^:\s]+)\s*:\s*(?<value>\S+)/u;
const SPACE_FIELD = /^\s*(?<key>\S+)\s+(?<value>\S+)/u;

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
const ProcMemInfo = Schema.Struct({
    total: UnsignedKibibytes,
    available: UnsignedKibibytes,
}).pipe(Schema.encodeKeys({ total: 'MemTotal', available: 'MemAvailable' }));
const ProcVmStat = Schema.Struct({
    faults: UnsignedNumber,
    pageins: UnsignedNumber,
    pageouts: UnsignedNumber,
    swapins: UnsignedNumber,
    swapouts: UnsignedNumber,
}).pipe(Schema.encodeKeys({ faults: 'pgfault', pageins: 'pgpgin', pageouts: 'pgpgout', swapins: 'pswpin', swapouts: 'pswpout' }));
const ProcStatus = Schema.Struct({
    threads: Schema.optionalKey(UnsignedNumber),
    virtual: Schema.optionalKey(UnsignedKibibytes),
}).pipe(Schema.encodeKeys({ threads: 'Threads', virtual: 'VmSize' }));
const ProcDiskIo = Schema.Struct({
    read: UnsignedBytes,
    write: UnsignedBytes,
}).pipe(Schema.encodeKeys({ read: 'read_bytes', write: 'write_bytes' }));
const ProcNetRow = Schema.Tuple([...TrafficColumns, ...IgnoredColumns, ...TrafficColumns, ...IgnoredColumns]);

// --- [SERVICES] ------------------------------------------------------------------------

class OsCounters extends Context.Service<
    OsCounters,
    {
        readonly interfaces?: Effect.Effect<readonly { readonly name: string; readonly traffic: Readonly<Record<'receive' | 'transmit', { readonly bytes: ByteSize.ByteSize; readonly packets: number; readonly errors: number; readonly dropped: number }>> }[], PlatformError.PlatformError> | undefined;
        readonly memory?: Effect.Effect<{ readonly used?: ByteSize.ByteSize | undefined; readonly paging?: { readonly faults: number; readonly pageins: number; readonly pageouts: number; readonly swapins: number; readonly swapouts: number } | undefined }, PlatformError.PlatformError> | undefined;
        readonly process?: Effect.Effect<{ readonly threads?: number | undefined; readonly virtual?: ByteSize.ByteSize | undefined; readonly descriptors?: number | undefined; readonly disk?: Readonly<Record<'read' | 'write', ByteSize.ByteSize>> | undefined }, PlatformError.PlatformError> | undefined;
    }
>()('@rasm/telemetry/os-counters/OsCounters') {
    static readonly linux = Layer.effect(
        OsCounters,
        Effect.map(FileSystem.FileSystem, (files) => ({
            interfaces: ignoreMissing(files.readFileString('/proc/net/dev')).pipe(Effect.map(Option.match({ onNone: Array.empty, onSome: parseProcNetDev }))),
            memory: readLinuxMemory(files),
            process: readLinuxProcess(files),
        })),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ignoreMissing = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) => effect.pipe(Effect.asSome, Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));

const parseProcFields = (pattern: RegExp) => (content: string) =>
    Record.fromEntries(
        Array.filterMap(content.split('\n'), (line) => {
            const groups = pattern.exec(line)?.groups;
            return groups?.['key'] !== undefined && groups['value'] !== undefined ? Result.succeed(Tuple.make(groups['key'], groups['value'])) : Result.failVoid;
        }),
    );

const readProcFields = <A>(files: FileSystem.FileSystem, path: string, pattern: RegExp, schema: Schema.Decoder<A>) => ignoreMissing(files.readFileString(path)).pipe(Effect.map(Option.map(parseProcFields(pattern))), Effect.map(Option.flatMap(Schema.decodeUnknownOption(schema))));

const parseProcNetDev = (table: string) =>
    Array.filterMap(table.split('\n'), (line) => {
        const colon = line.lastIndexOf(':');
        const name = colon > 0 ? line.slice(0, colon).trim() : '';
        if (name === '') {
            return Result.failVoid;
        }
        return Schema.decodeUnknownResult(ProcNetRow)(
            line
                .slice(colon + 1)
                .trim()
                .split(/\s+/u),
        ).pipe(
            Result.mapBoth({
                onFailure: Function.constVoid,
                onSuccess: (row) => ({
                    name,
                    traffic: {
                        receive: { bytes: row[0], packets: row[1], errors: row[2], dropped: row[3] },
                        transmit: { bytes: row[8], packets: row[9], errors: row[10], dropped: row[11] },
                    },
                }),
            }),
        );
    });

const readLinuxMemory = Effect.fnUntraced(function* (files: FileSystem.FileSystem) {
    const [mem, paging] = yield* Effect.all([readProcFields(files, '/proc/meminfo', COLON_FIELD, ProcMemInfo), readProcFields(files, '/proc/vmstat', SPACE_FIELD, ProcVmStat)], { concurrency: 'unbounded' });
    return {
        ...(Option.isSome(mem) ? { used: Option.getOrElse(ByteSize.subtract(mem.value.total, mem.value.available), Function.constant(ByteSize.zero)) } : undefined),
        ...(Option.isSome(paging) ? { paging: paging.value } : undefined),
    };
});

const readLinuxProcess = Effect.fnUntraced(function* (files: FileSystem.FileSystem) {
    const [status, disk, entries] = yield* Effect.all([readProcFields(files, '/proc/self/status', COLON_FIELD, ProcStatus), readProcFields(files, '/proc/self/io', COLON_FIELD, ProcDiskIo), ignoreMissing(files.readDirectory('/proc/self/fd'))], { concurrency: 'unbounded' });
    return {
        ...Option.getOrUndefined(status),
        ...(Option.isSome(entries) ? { descriptors: Math.max(0, entries.value.length - 1) } : undefined),
        ...(Option.isSome(disk) ? { disk: disk.value } : undefined),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { OsCounters };
