import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import process from 'node:process';
import { Array, Context, Effect, Layer, Record, Result } from 'effect';
import { DarwinFfi } from '#/ffi';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IFMIB = {
    count: [4, 18, 0, 1, 1],
    data: [4, 18, 0, 2, 0, 1],
    index: 4,
    size: 180,
    nameSize: 16,
    flags: 20,
    running: 0x01 | 0x40,
    sendDrops: 32,
    counters: { receive: { bytes: 116, packets: 76, errors: 84, dropped: 148 }, transmit: { bytes: 124, packets: 92, errors: 100 } },
} as const;
const VM = { flavor: 4, size: 416, pages: { internal: 140, purgeable: 88, wired: 12, compressor: 128 }, events: { faults: 48, pageins: 32, pageouts: 40, swapins: 112, swapouts: 120 } } as const;
const PROC = { listFds: 1, fdInfo: 8, taskInfo: 4, taskSize: 96, task: { virtual: 0, switches: 80, threads: 84 } } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class SystemMetrics extends Context.Service<SystemMetrics>()('@rasm/darwin/metrics/SystemMetrics', {
    make: Effect.gen(function* () {
        const { ffi, lib, native, refused, machRefused } = yield* DarwinFfi;
        const [page, host] = [Number(ffi.getUint64(lib.getSymbol('vm_kernel_page_size'))), native.mach_host_self()];
        const interfaces = Effect.suspend(() => {
            const [count, length, data, record] = [new Int32Array(1), new BigUint64Array(1), Int32Array.from(IFMIB.data), Buffer.alloc(IFMIB.size)];
            const sysctl = (name: Int32Array, into: Int32Array | Buffer) => {
                length[0] = BigInt(into.byteLength);
                return native.sysctl(name, name.length, into, length, null, 0n) === 0 ? 0 : ffi.getInt32(native.__error());
            };
            const listed = sysctl(Int32Array.from(IFMIB.count), count);
            return listed === 0
                ? Effect.filterMapEffect(
                      Array.makeBy(Math.max(count[0] ?? 0, 0), (index) => index + 1),
                      (index) => {
                          data[IFMIB.index] = index;
                          const code = sysctl(data, record);
                          const running = code === 0 && (record.readUInt32LE(IFMIB.flags) & IFMIB.running) === IFMIB.running;
                          const nul = record.subarray(0, IFMIB.nameSize).indexOf(0);
                          return code === 0 || code === constants.errno.ENOENT
                              ? Effect.succeed(
                                    running ? Result.succeed({ name: record.toString('utf-8', 0, nul === -1 ? IFMIB.nameSize : nul), traffic: { receive: counts(record, IFMIB.counters.receive), transmit: { ...counts(record, IFMIB.counters.transmit), dropped: record.readUInt32LE(IFMIB.sendDrops) } } }) : Result.failVoid,
                                )
                              : refused(`sysctl IFMIB_IFDATA ${index}`, code);
                      },
                  )
                : refused('sysctl IFMIB_IFCOUNT', listed);
        });
        const memory = Effect.suspend(() => {
            const [statistics, count] = [Buffer.alloc(VM.size), Uint32Array.of(VM.size / Uint32Array.BYTES_PER_ELEMENT)];
            const code = native.host_statistics64(host, VM.flavor, statistics, count);
            const { internal, purgeable, wired, compressor } = Record.map(VM.pages, (offset) => statistics.readUInt32LE(offset) * page);
            return code === 0 ? Effect.succeed({ used: internal - purgeable + wired + compressor, ...counts(statistics, VM.events) }) : machRefused('host_statistics64 HOST_VM_INFO64', code);
        });
        const task = Effect.suspend(() => {
            const info = Buffer.alloc(PROC.taskSize);
            if (native.proc_pidinfo(process.pid, PROC.taskInfo, 0n, info, info.length) !== info.length) {
                return refused(`proc_pidinfo ${process.pid}`);
            }
            const needed = native.proc_pidinfo(process.pid, PROC.listFds, 0n, null, 0);
            if (needed <= 0) {
                return refused(`proc_pidinfo ${process.pid}`);
            }
            const descriptors = Buffer.alloc(needed);
            const held = native.proc_pidinfo(process.pid, PROC.listFds, 0n, descriptors, descriptors.length);
            return held > 0 ? Effect.succeed({ virtual: Number(info.readBigUInt64LE(PROC.task.virtual)), switches: info.readInt32LE(PROC.task.switches), threads: info.readInt32LE(PROC.task.threads), descriptors: held / PROC.fdInfo }) : refused(`proc_pidinfo ${process.pid}`);
        });
        return { interfaces, memory, task };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const counts = <K extends string>(buffer: Buffer, offsets: Readonly<Record<K, number>>) => Record.map(offsets, (offset) => Number(buffer.readBigUInt64LE(offset)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SystemMetrics };
