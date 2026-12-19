import { DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE, NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT } from '@opentelemetry/semantic-conventions/incubating';
import { Array, ByteSize, Context, Effect, FileSystem, Iterable, Number, Option, type PlatformError, Predicate, Record, Result, Schema, String, UndefinedOr, flow } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Digits = Schema.String.check(Schema.isPattern(/^\d+$/v));
const Count = Digits.pipe(Schema.decodeTo(Schema.FiniteFromString));
const Size = Digits.pipe(Schema.decodeTo(Schema.BigIntFromString));
const Bytes = Size.pipe(Schema.decodeTo(Schema.ByteSizeFromBigInt));
const Transfer = Schema.Tuple([Bytes, Count, Count, Count, Digits, Digits, Digits, Digits]);
const traffic = Schema.decodeUnknownResult(Schema.Tuple([Schema.NonEmptyString, Transfer, Transfer]));
const Memory = Schema.Struct({ MemAvailable: Size });
const Status = Schema.Struct({ Threads: Schema.optionalKey(Count), VmSize: Schema.optionalKey(Size) });
const Paging = Schema.Struct({ faults: Count, pageins: Count, pageouts: Count, swapins: Count, swapouts: Count }).pipe(Schema.encodeKeys({ faults: 'pgfault', pageins: 'pgpgin', pageouts: 'pgpgout', swapins: 'pswpin', swapouts: 'pswpout' }));
const Disk = Schema.Struct({ [DISK_IO_DIRECTION_VALUE_READ]: Bytes, [DISK_IO_DIRECTION_VALUE_WRITE]: Bytes }).pipe(Schema.encodeKeys({ [DISK_IO_DIRECTION_VALUE_READ]: 'read_bytes', [DISK_IO_DIRECTION_VALUE_WRITE]: 'write_bytes' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const transfer = ([bytes, packets, errors, dropped]: typeof Transfer.Type) => ({ bytes, packets, errors, dropped });
const network = (content: string) =>
    Array.filterMap(String.linesIterator(content), (line) => {
        const [device, ...values] = line.trim().split(/:\s*|\s+/v);
        return traffic([device, ...Array.chunksOf(values, Transfer.elements.length)]).pipe(Result.map(([name, received, sent]) => ({ name, traffic: { [NETWORK_IO_DIRECTION_VALUE_RECEIVE]: transfer(received), [NETWORK_IO_DIRECTION_VALUE_TRANSMIT]: transfer(sent) } })));
    });

const read = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>): Effect.Effect<Option.Option<A>, PlatformError.PlatformError> => effect.pipe(Effect.asSome, Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));

// --- [SERVICES] ------------------------------------------------------------------------

class OsCounters extends Context.Service<
    OsCounters,
    {
        readonly interfaces: Effect.Effect<readonly ReturnType<typeof network>[number][], PlatformError.PlatformError>;
        readonly memory: Effect.Effect<{ readonly used?: ByteSize.ByteSize; readonly available?: ByteSize.ByteSize; readonly paging?: typeof Paging.Type | undefined }, PlatformError.PlatformError>;
        readonly process: Effect.Effect<{ readonly threads?: number; readonly virtual?: ByteSize.ByteSize; readonly descriptors?: number | undefined; readonly disk?: typeof Disk.Type | undefined }, PlatformError.PlatformError>;
    }
>()('@rasm/metrics/os-counters/OsCounters', {
    make: (root = '/proc') =>
        FileSystem.FileSystem.useSync((files) => {
            const proc = <S extends Schema.ConstraintDecoder<unknown>>(path: string, schema: S) => {
                const decode = flow(
                    String.linesIterator,
                    Iterable.map((line) => line.trim().split(/:?\s+/v, 2)),
                    Iterable.filter(Predicate.isTupleOf(2)),
                    Record.fromEntries,
                    Schema.decodeUnknownOption(schema),
                );
                return read(files.readFileString(`${root}/${path}`)).pipe(Effect.map(Option.flatMap(decode)), Effect.map(Option.getOrUndefined));
            };
            return {
                interfaces: read(files.readFileString(`${root}/net/dev`)).pipe(Effect.map(Option.match({ onNone: Array.empty, onSome: network }))),
                memory: Effect.all({ paging: proc('vmstat', Paging), info: proc('meminfo', Memory) }, { concurrency: 'unbounded' }).pipe(Effect.map(({ paging, info }) => ({ paging, ...UndefinedOr.map(info, ({ MemAvailable }) => ({ available: ByteSize.kibibytes(MemAvailable) })) }))),
                process: Effect.all({ status: proc('self/status', Status), disk: proc('self/io', Disk), entries: read(files.readDirectory(`${root}/self/fd`)) }, { concurrency: 'unbounded' }).pipe(
                    Effect.map(({ status, disk, entries }) => ({
                        ...UndefinedOr.map(status?.Threads, (threads) => ({ threads })),
                        ...UndefinedOr.map(status?.VmSize, (size) => ({ virtual: ByteSize.kibibytes(size) })),
                        descriptors: entries.pipe(
                            Option.map((list) => Number.max(0, list.length - 1)),
                            Option.getOrUndefined,
                        ),
                        disk,
                    })),
                ),
            };
        }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { OsCounters };
