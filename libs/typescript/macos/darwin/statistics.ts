import { Buffer } from 'node:buffer';
import process from 'node:process';
import { OsCounters } from '@rasm/telemetry/os-counters';
import { Array, ByteSize, Effect, Layer, PlatformError, Record, Result } from 'effect';
import { Ffi } from '#/ffi';
import { Processes } from '#/processes';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type FfiService = Ffi['Service'];
type ResourceUsageEffect = ReturnType<Processes['Service']['resourceUsage']>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const { ifmibdata, vm_statistics64: vmStruct, proc_taskinfo: taskinfoStruct, proc_fdinfo: fdinfoStruct } = sdk.structs;
const { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT, IFMIB_IFDATA, IFDATA_GENERAL, IFF_UP, IFF_RUNNING, HOST_VM_INFO64, HOST_VM_INFO64_COUNT, PROC_PIDLISTFDS, PROC_PIDTASKINFO } = sdk.constants;
const VM_FIELDS = { ...vmStruct.fields, ...vmStruct.units.vm_kernel_page_size } as const;
const REQUIRED_VM_WORDS = Math.ceil(Ffi.minBytes(VM_FIELDS) / Uint32Array.BYTES_PER_ELEMENT);
const RUNNING_FLAGS = IFF_UP | IFF_RUNNING;
const IFCOUNT_MIB = Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT);
const TRAFFIC = {
    receive: { bytes: 'ifmd_data.ifi_ibytes', packets: 'ifmd_data.ifi_ipackets', errors: 'ifmd_data.ifi_ierrors', dropped: 'ifmd_data.ifi_iqdrops' },
    transmit: { bytes: 'ifmd_data.ifi_obytes', packets: 'ifmd_data.ifi_opackets', errors: 'ifmd_data.ifi_oerrors', dropped: 'ifmd_snd_drops' },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInterface = Ffi.decodeStruct({ ...ifmibdata.fields, ...ifmibdata.units.bytes });
const decodeVm = Ffi.decodeStruct(VM_FIELDS);
const decodeTask = Ffi.decodeStruct({ ...taskinfoStruct.fields, ...taskinfoStruct.units.bytes });
const readSysctl = <Into extends Int32Array | Buffer>({ native, failPosix }: FfiService, mib: Int32Array, into: Into) =>
    Effect.suspend(() => {
        const length = BigUint64Array.of(BigInt(into.byteLength));
        if (native.sysctl(mib, mib.length, into, length, null, 0n) !== 0) {
            return failPosix({ module: OsCounters.key, method: 'interfaces', syscall: 'sysctl', pathOrDescriptor: mib.join('.') });
        }
        const [read = 0n] = length;
        return read === BigInt(into.byteLength) ? Effect.succeed(into) : PlatformError.systemError({ _tag: 'InvalidData', module: OsCounters.key, method: 'interfaces', syscall: 'sysctl', pathOrDescriptor: mib.join('.'), description: `sysctl wrote ${read} of ${into.byteLength} bytes` });
    });
const decodeRunningInterface = (record: Buffer) => {
    const values = decodeInterface(record);
    if ((values.ifmd_flags & RUNNING_FLAGS) !== RUNNING_FLAGS) {
        return Result.failVoid;
    }
    return Result.succeed({
        name: values.ifmd_name,
        traffic: Record.map(TRAFFIC, ({ bytes, packets, errors, dropped }) => ({
            bytes: ByteSize.bytes(values[bytes]),
            packets: Number(values[packets]),
            errors: Number(values[errors]),
            dropped: Number(values[dropped]),
        })),
    });
};
const readInterfaces = Effect.fnUntraced(function* (bindings: FfiService) {
    const [rows = 0] = yield* readSysctl(bindings, IFCOUNT_MIB, new Int32Array(1));
    const mibs = rows > 0 ? Array.makeBy(rows, (row) => Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, row + 1, IFDATA_GENERAL)) : [];
    return yield* Effect.filterMapEffect(mibs, (mib) =>
        readSysctl(bindings, mib, Buffer.alloc(ifmibdata.size)).pipe(
            Effect.map(decodeRunningInterface),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
        ),
    );
});
const readMemory = Effect.fnUntraced(function* ({ native, failMach }: FfiService, host: number, page: bigint) {
    const call = { module: OsCounters.key, method: 'memory', syscall: 'host_statistics64' };
    const statistics = Buffer.alloc(vmStruct.size);
    const count = Uint32Array.of(HOST_VM_INFO64_COUNT);
    const code = native.host_statistics64(host, HOST_VM_INFO64, statistics, count);
    if (code !== 0) {
        return yield* failMach(call, code);
    }
    const [written = 0] = count;
    if (written < REQUIRED_VM_WORDS) {
        return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `host_statistics64 wrote ${written} of ${REQUIRED_VM_WORDS} words` });
    }
    const values = decodeVm(statistics);
    const pages = Math.max(0, values.internal_page_count - values.purgeable_count) + values.wire_count + values.compressor_page_count;
    return {
        used: ByteSize.bytes(page * BigInt(pages)),
        paging: {
            faults: Number(values.faults),
            pageins: Number(values.pageins),
            pageouts: Number(values.pageouts),
            swapins: Number(values.swapins),
            swapouts: Number(values.swapouts),
        },
    };
});
const readFdBytes = Effect.fnUntraced(function* ({ native, readErrno, clearErrno, failPosix }: FfiService, call: Parameters<FfiService['failPosix']>[0]) {
    clearErrno();
    const needed = native.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, null, 0);
    if (needed < 0 || (needed === 0 && readErrno() !== 0)) {
        return yield* failPosix(call);
    }
    if (needed === 0) {
        return 0;
    }
    let capacity = Math.max(needed + fdinfoStruct.size * 16, fdinfoStruct.size * 16);
    for (let attempt = 0; attempt < 4; attempt += 1) {
        const buffer = Buffer.alloc(capacity);
        clearErrno();
        const held = native.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, buffer, buffer.length);
        if (held < 0) {
            return yield* failPosix(call);
        }
        if (held === 0) {
            const error = readErrno();
            return error === 0 ? 0 : yield* failPosix(call, error);
        }
        if (held < buffer.length) {
            return held;
        }
        if (attempt === 3) {
            return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `proc_pidinfo filled ${held} byte fd buffer` });
        }
        capacity *= 2;
    }
    return 0;
});
const readProcess = Effect.fnUntraced(function* (ffi: FfiService, readUsage: ResourceUsageEffect) {
    const { native, readErrno, clearErrno, failPosix } = ffi;
    const call = { module: OsCounters.key, method: 'process', syscall: 'proc_pidinfo', pathOrDescriptor: process.pid };
    const info = Buffer.alloc(taskinfoStruct.size);
    clearErrno();
    const written = native.proc_pidinfo(process.pid, PROC_PIDTASKINFO, 0n, info, info.length);
    if (written < 0 || (written === 0 && readErrno() !== 0)) {
        return yield* failPosix(call);
    }
    if (written !== info.length) {
        return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `proc_pidinfo wrote ${written} of ${info.length} bytes` });
    }
    const held = yield* readFdBytes(ffi, call);
    if (held % fdinfoStruct.size !== 0) {
        return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `proc_pidinfo wrote ${held} bytes, not a multiple of ${fdinfoStruct.size}` });
    }
    const usage = yield* readUsage;
    const decoded = decodeTask(info);
    return {
        threads: decoded.pti_threadnum,
        virtual: ByteSize.bytes(decoded.pti_virtual_size),
        descriptors: held / fdinfoStruct.size,
        disk: { read: usage.ri_diskio_bytesread, write: usage.ri_diskio_byteswritten },
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const KernelStatistics = Layer.effect(
    OsCounters,
    Effect.gen(function* () {
        const [bindings, processes] = yield* Effect.all([Ffi, Processes]);
        const self = yield* processes.instance(process.pid);
        const { mach_task_self_: machTaskSelf } = bindings.symbols;
        const page = bindings.ffi.getUint64(bindings.symbols.vm_kernel_page_size);
        const machTask = bindings.ffi.getUint32(machTaskSelf);
        const releaseHost = (port: number) =>
            Effect.sync(() => {
                bindings.native.mach_port_deallocate(machTask, port);
            });
        const host = yield* Effect.acquireRelease(
            Effect.suspend(() => {
                const port = bindings.native.mach_host_self();
                return port === 0 ? PlatformError.systemError({ _tag: 'Unknown', module: OsCounters.key, method: 'make', syscall: 'mach_host_self', description: 'mach_host_self returned null port' }) : Effect.succeed(port);
            }),
            releaseHost,
        );
        return {
            interfaces: readInterfaces(bindings),
            memory: readMemory(bindings, host, page),
            process: readProcess(bindings, processes.resourceUsage(self)),
        };
    }),
).pipe(Layer.provide([Ffi.layer, Processes.layer]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { KernelStatistics };
