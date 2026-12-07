import { Buffer } from 'node:buffer';
import process from 'node:process';
import { DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE, NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT } from '@opentelemetry/semantic-conventions/incubating';
import { OsCounters } from '@rasm/telemetry/os-counters';
import { Array, ByteSize, Effect, Layer, PlatformError, Record, Result } from 'effect';
import { Ffi } from '#/ffi';
import { Processes } from '#/processes';
import { sdk } from '#/sdk';

// --- [COMPOSITION] ---------------------------------------------------------------------

const KernelStatistics = Effect.gen(function* () {
    const [{ ffi, functions, symbols, checkErrno, checkMach }, processes] = yield* Effect.all([Ffi, Processes]);
    const { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT, IFMIB_IFDATA, IFDATA_GENERAL, IFF_UP, IFF_RUNNING, HOST_VM_INFO64, HOST_VM_INFO64_COUNT, PROC_PIDLISTFDS, PROC_PIDTASKINFO } = sdk.constants;
    const { ifmibdata, vm_statistics64, proc_taskinfo, proc_fdinfo } = sdk.structs;
    const self = yield* processes.instance(process.pid);
    const { mach_task_self_ } = symbols;
    const task = ffi.getUint32(mach_task_self_);
    const host = yield* Effect.acquireRelease(
        Effect.sync(() => functions.mach_host_self()),
        (port) =>
            Effect.sync(() => {
                functions.mach_port_deallocate(task, port);
            }),
    );
    const sysctl = <Into extends Int32Array | Buffer>(mib: Int32Array, into: Into) =>
        checkErrno({ module: OsCounters.key, method: 'interfaces', syscall: functions.sysctl.name, pathOrDescriptor: mib.join('.') }, () => functions.sysctl(mib, mib.length, into, BigUint64Array.of(BigInt(into.byteLength)), null, 0n)).pipe(Effect.as(into));
    const call = { module: OsCounters.key, method: 'process', syscall: functions.proc_pidinfo.name, pathOrDescriptor: process.pid };
    const listDescriptors = (capacity: number): Effect.Effect<number, PlatformError.PlatformError> =>
        Effect.suspend(() => {
            const buffer = Buffer.alloc(capacity);
            return checkErrno(call, () => functions.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, buffer, capacity)).pipe(
                Effect.filterOrElse(
                    (held) => held < capacity,
                    () => listDescriptors(capacity * 2),
                ),
            );
        });
    return {
        interfaces: Effect.gen(function* () {
            const [rows = 0] = yield* sysctl(Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT), new Int32Array(1));
            const records = yield* Effect.filterMapEffect(Array.allocate(rows).keys(), (row) =>
                sysctl(Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, row + 1, IFDATA_GENERAL), Buffer.alloc(ifmibdata.size)).pipe(
                    Effect.map(Result.succeed),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                ),
            );
            return records
                .map(Ffi.decodeStruct({ ...ifmibdata.fields, ...ifmibdata.units.bytes }))
                .filter(({ ifmd_flags }) => (ifmd_flags & (IFF_UP | IFF_RUNNING)) === (IFF_UP | IFF_RUNNING))
                .map((values) => ({
                    name: values.ifmd_name,
                    traffic: Record.map(
                        {
                            [NETWORK_IO_DIRECTION_VALUE_RECEIVE]: { bytes: 'ifmd_data.ifi_ibytes', packets: 'ifmd_data.ifi_ipackets', errors: 'ifmd_data.ifi_ierrors', dropped: 'ifmd_data.ifi_iqdrops' },
                            [NETWORK_IO_DIRECTION_VALUE_TRANSMIT]: { bytes: 'ifmd_data.ifi_obytes', packets: 'ifmd_data.ifi_opackets', errors: 'ifmd_data.ifi_oerrors', dropped: 'ifmd_snd_drops' },
                        } as const,
                        ({ bytes, packets, errors, dropped }) => ({ bytes: ByteSize.bytes(values[bytes]), packets: Number(values[packets]), errors: Number(values[errors]), dropped: Number(values[dropped]) }),
                    ),
                }));
        }),
        memory: Effect.suspend(() => {
            const statistics = Buffer.alloc(vm_statistics64.size);
            return checkMach({ module: OsCounters.key, method: 'memory', syscall: functions.host_statistics64.name }, () => functions.host_statistics64(host, HOST_VM_INFO64, statistics, Uint32Array.of(HOST_VM_INFO64_COUNT))).pipe(
                Effect.map(() => {
                    const values = Ffi.decodeStruct({ ...vm_statistics64.fields, ...vm_statistics64.units.vm_kernel_page_size })(statistics);
                    return {
                        used: ByteSize.bytes(ffi.getUint64(symbols.vm_kernel_page_size) * BigInt(Math.max(0, values.internal_page_count - values.purgeable_count) + values.wire_count + values.compressor_page_count)),
                        paging: { faults: Number(values.faults), pageins: Number(values.pageins), pageouts: Number(values.pageouts), swapins: Number(values.swapins), swapouts: Number(values.swapouts) },
                    };
                }),
            );
        }),
        process: Effect.gen(function* () {
            const info = Buffer.alloc(proc_taskinfo.size);
            const decoded = yield* checkErrno(call, () => functions.proc_pidinfo(process.pid, PROC_PIDTASKINFO, 0n, info, info.length)).pipe(
                Effect.filterOrFail(
                    (written) => written === info.length,
                    (written) => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `proc_pidinfo wrote ${written} of ${info.length} bytes` }),
                ),
                Effect.map(() => Ffi.decodeStruct({ ...proc_taskinfo.fields, ...proc_taskinfo.units.bytes })(info)),
            );
            const descriptors = yield* checkErrno(call, () => functions.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, null, 0)).pipe(Effect.flatMap((needed) => listDescriptors(Math.max(needed + proc_fdinfo.size * 16, proc_fdinfo.size * 16))));
            const usage = yield* processes.resourceUsage(self);
            return {
                threads: decoded.pti_threadnum,
                virtual: ByteSize.bytes(decoded.pti_virtual_size),
                descriptors: descriptors / proc_fdinfo.size,
                disk: { [DISK_IO_DIRECTION_VALUE_READ]: usage.ri_diskio_bytesread, [DISK_IO_DIRECTION_VALUE_WRITE]: usage.ri_diskio_byteswritten },
            };
        }),
    };
}).pipe(Layer.effect(OsCounters), Layer.provide([Ffi.layer, Processes.layer]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { KernelStatistics };
