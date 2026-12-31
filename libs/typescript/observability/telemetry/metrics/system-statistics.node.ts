import { readdirSync, readFileSync } from 'node:fs';
import { DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE, NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT } from '@opentelemetry/semantic-conventions/incubating';
import { systemError } from '@rasm/errors/system-error';
import { Array, ByteSize, Context, Effect, Iterable, Layer, Option, type PlatformError, Predicate, Record, Result, Schema, String, UndefinedOr, flow } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Digits = Schema.String.check(Schema.isPattern(/^\d+$/v));
const Count = Digits.pipe(Schema.decodeTo(Schema.FiniteFromString));
const Size = Digits.pipe(Schema.decodeTo(Schema.BigIntFromString));
const Bytes = Size.pipe(Schema.decodeTo(Schema.ByteSizeFromBigInt));
const Disk = Schema.Struct({ [DISK_IO_DIRECTION_VALUE_READ]: Bytes, [DISK_IO_DIRECTION_VALUE_WRITE]: Bytes }).pipe(Schema.encodeKeys({ [DISK_IO_DIRECTION_VALUE_READ]: 'read_bytes', [DISK_IO_DIRECTION_VALUE_WRITE]: 'write_bytes' }));
const Memory = Schema.Struct({ MemAvailable: Size });
const Paging = Schema.Struct({ faults: Count, majorFaults: Schema.optionalKey(Count), pageins: Schema.optionalKey(Count), pageouts: Schema.optionalKey(Count), swapins: Count, swapouts: Count }).pipe(Schema.encodeKeys({ faults: 'pgfault', majorFaults: 'pgmajfault', swapins: 'pswpin', swapouts: 'pswpout' }));
const Status = Schema.Struct({ Threads: Schema.optionalKey(Count), VmSize: Schema.optionalKey(Size) });
const Transfer = Schema.Tuple([Bytes, Count, Count, Count, Digits, Digits, Digits, Digits]);

class SystemStatistics extends Context.Service<
    SystemStatistics,
    {
        readonly interfaces: Effect.Effect<readonly ReturnType<typeof network>[number][], PlatformError.PlatformError>;
        readonly memory: Effect.Effect<{ readonly used?: ByteSize.ByteSize; readonly available?: ByteSize.ByteSize; readonly paging?: typeof Paging.Type | undefined }, PlatformError.PlatformError>;
        readonly process: Effect.Effect<{ readonly threads?: number; readonly virtual?: ByteSize.ByteSize; readonly descriptors?: number | undefined; readonly disk?: typeof Disk.Type | undefined }, PlatformError.PlatformError>;
    }
>()('@rasm/telemetry/metrics/system-statistics.node/SystemStatistics') {
    static readonly fromProc = (root = '/proc'): SystemStatistics['Service'] => {
        const read = <A>(path: string, method: keyof SystemStatistics['Service'], run: (path: string) => A) => {
            const file = `${root}/${path}`;
            return Effect.try({ try: () => run(file), catch: systemError({ module: SystemStatistics.key, method, pathOrDescriptor: file }) }).pipe(Effect.catchReasons('PlatformError', { NotFound: () => Effect.undefined, PermissionDenied: () => Effect.undefined }));
        };
        const lines = (file: string) => String.linesIterator(readFileSync(file, 'utf-8'));
        const properties = flow(
            lines,
            Iterable.map((line) => line.trim().split(/:?\s+/v, 2)),
            Iterable.filter(Predicate.isTupleOf(2)),
            Record.fromEntries,
        );
        const fields = <S extends Schema.ConstraintDecoder<unknown>>(path: string, method: keyof SystemStatistics['Service'], schema: S) => read(path, method, flow(properties, Schema.decodeUnknownOption(schema), Option.getOrUndefined));
        return {
            interfaces: Effect.map(read('net/dev', 'interfaces', flow(lines, network)), (interfaces) => interfaces ?? []),
            memory: Effect.zipWith(fields('vmstat', 'memory', Paging), fields('meminfo', 'memory', Memory), (paging, info) => ({ paging, ...UndefinedOr.map(info, ({ MemAvailable }) => ({ available: ByteSize.kibibytes(MemAvailable) })) })),
            process: Effect.all([fields('self/status', 'process', Status), fields('self/io', 'process', Disk), read('self/fd', 'process', (folder) => readdirSync(folder).length - 1)]).pipe(
                Effect.map(([status, disk, descriptors]) => ({ ...UndefinedOr.map(status?.Threads, (threads) => ({ threads })), ...UndefinedOr.map(status?.VmSize, (size) => ({ virtual: ByteSize.kibibytes(size) })), descriptors, disk })),
            ),
        };
    };

    static readonly layer = Layer.sync(this, () => this.fromProc());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const traffic = Schema.decodeUnknownResult(Schema.Tuple([Schema.NonEmptyString, Transfer, Transfer]));
const transfer = ([bytes, packets, errors, drops]: typeof Transfer.Type) => ({ bytes, packets, errors, drops });

const network = (rows: Iterable<string>) =>
    Array.filterMap(rows, (line) => {
        const [device, ...values] = line.trim().split(/:\s*|\s+/v);
        return traffic([device, ...Array.chunksOf(values, Transfer.elements.length)]).pipe(Result.map(([name, inbound, outbound]) => ({ name, traffic: { [NETWORK_IO_DIRECTION_VALUE_RECEIVE]: transfer(inbound), [NETWORK_IO_DIRECTION_VALUE_TRANSMIT]: transfer(outbound) } })));
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SystemStatistics };
