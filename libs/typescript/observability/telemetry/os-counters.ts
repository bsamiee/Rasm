import { Array, ByteSize, Context, Effect, FileSystem, Layer, Option, type PlatformError, Record, Result, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const NonNegativeBigInt = Schema.BigIntFromString.check(Schema.isGreaterThanOrEqualToBigInt(0n));
const NonNegativeInt = Schema.String.check(Schema.isPattern(/^[0-9]+$/u)).pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt())));
const ProcNetRow = Schema.Tuple([NonNegativeBigInt, NonNegativeInt, NonNegativeInt, NonNegativeInt, Schema.String, Schema.String, Schema.String, Schema.String, NonNegativeBigInt, NonNegativeInt, NonNegativeInt, NonNegativeInt, Schema.String, Schema.String, Schema.String, Schema.String]);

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
            interfaces: readLinuxInterfaces(files),
            memory: readLinuxMemory(files),
            process: readLinuxProcess(files),
        })),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const asOptionalProc = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) => effect.pipe(Effect.asSome, Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));

const parseKeyValues = (content: string, separator: ':' | ' ') =>
    Record.fromEntries(
        Array.filterMap(content.split('\n'), (line) => {
            const trimmed = line.trim();
            const index = separator === ':' ? trimmed.indexOf(':') : trimmed.search(/\s/u);
            if (index <= 0) {
                return Result.failVoid;
            }
            const key = trimmed.slice(0, index).trim();
            const value = trimmed.slice(index + 1).trim();
            return key === '' || value === '' ? Result.failVoid : Result.succeed([key, value] as const);
        }),
    );

const decodeFirstToken = <A>(schema: Schema.Codec<A, string>, raw: string | undefined) => {
    if (raw === undefined) {
        return Option.none<A>();
    }
    const end = raw.search(/\s/u);
    return Schema.decodeOption(schema)(end === -1 ? raw : raw.slice(0, end));
};

const parseProcNetDev = (table: string) =>
    Array.filterMap(table.split('\n'), (line) => {
        const colon = line.lastIndexOf(':');
        if (colon <= 0) {
            return Result.failVoid;
        }
        const name = line.slice(0, colon).trim();
        if (name === '') {
            return Result.failVoid;
        }
        return Option.match(
            Schema.decodeUnknownOption(ProcNetRow)(
                line
                    .slice(colon + 1)
                    .trim()
                    .split(/\s+/u),
            ),
            {
                onNone: () => Result.failVoid,
                onSome: (row) =>
                    Result.succeed({
                        name,
                        traffic: {
                            receive: { bytes: ByteSize.bytes(row[0]), packets: row[1], errors: row[2], dropped: row[3] },
                            transmit: { bytes: ByteSize.bytes(row[8]), packets: row[9], errors: row[10], dropped: row[11] },
                        },
                    }),
            },
        );
    });

const readLinuxInterfaces = (files: FileSystem.FileSystem) =>
    files.readFileString('/proc/net/dev').pipe(
        Effect.map(parseProcNetDev),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<ReturnType<typeof parseProcNetDev>[number]>())),
    );

const readLinuxMemory = Effect.fnUntraced(function* (files: FileSystem.FileSystem) {
    const [meminfo, vmstat] = yield* Effect.all([asOptionalProc(files.readFileString('/proc/meminfo')), asOptionalProc(files.readFileString('/proc/vmstat'))], { concurrency: 'unbounded' });
    const info = Option.map(meminfo, (text) => parseKeyValues(text, ':'));
    const used = Option.all({
        total: Option.flatMap(info, (fields) => decodeFirstToken(NonNegativeBigInt, fields['MemTotal'])),
        available: Option.flatMap(info, (fields) => decodeFirstToken(NonNegativeBigInt, fields['MemAvailable'])),
    }).pipe(Option.flatMap(({ total, available }) => ByteSize.subtract(ByteSize.kibibytes(total), ByteSize.kibibytes(available))));
    const paging = Option.flatMap(vmstat, (text) => {
        const fields = parseKeyValues(text, ' ');
        return Option.all({
            faults: decodeFirstToken(NonNegativeInt, fields['pgfault']),
            pageins: decodeFirstToken(NonNegativeInt, fields['pgpgin']),
            pageouts: decodeFirstToken(NonNegativeInt, fields['pgpgout']),
            swapins: decodeFirstToken(NonNegativeInt, fields['pswpin']),
            swapouts: decodeFirstToken(NonNegativeInt, fields['pswpout']),
        });
    });
    return {
        ...used.pipe(
            Option.map((value) => ({ used: value })),
            Option.getOrUndefined,
        ),
        ...paging.pipe(
            Option.map((value) => ({ paging: value })),
            Option.getOrUndefined,
        ),
    };
});

const readLinuxProcess = Effect.fnUntraced(function* (files: FileSystem.FileSystem) {
    const [status, io, entries] = yield* Effect.all([asOptionalProc(files.readFileString('/proc/self/status')), asOptionalProc(files.readFileString('/proc/self/io')), asOptionalProc(files.readDirectory('/proc/self/fd'))], { concurrency: 'unbounded' });
    const statusFields = Option.map(status, (text) => parseKeyValues(text, ':'));
    const threads = Option.flatMap(statusFields, (fields) => decodeFirstToken(NonNegativeInt, fields['Threads']));
    const virtual = Option.flatMap(statusFields, (fields) => decodeFirstToken(NonNegativeBigInt, fields['VmSize'])).pipe(Option.map(ByteSize.kibibytes));
    const descriptors = Option.map(entries, (items) => Math.max(0, items.length - 1));
    const disk = Option.flatMap(io, (text) => {
        const fields = parseKeyValues(text, ':');
        return Option.all({
            read: decodeFirstToken(NonNegativeBigInt, fields['read_bytes']).pipe(Option.map(ByteSize.bytes)),
            write: decodeFirstToken(NonNegativeBigInt, fields['write_bytes']).pipe(Option.map(ByteSize.bytes)),
        });
    });
    return {
        ...threads.pipe(
            Option.map((value) => ({ threads: value })),
            Option.getOrUndefined,
        ),
        ...virtual.pipe(
            Option.map((value) => ({ virtual: value })),
            Option.getOrUndefined,
        ),
        ...descriptors.pipe(
            Option.map((value) => ({ descriptors: value })),
            Option.getOrUndefined,
        ),
        ...disk.pipe(
            Option.map((value) => ({ disk: value })),
            Option.getOrUndefined,
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { OsCounters };
