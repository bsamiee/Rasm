import { Buffer } from 'node:buffer';
import process from 'node:process';
import { SystemSamples } from '@rasm/telemetry/system';
import { Array, Effect, flow, Layer, Record, Result } from 'effect';
import { DarwinFfi, decoder, text } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRAFFIC = {
    receive: { bytes: 'ifmd_data.ifi_ibytes', packets: 'ifmd_data.ifi_ipackets', errors: 'ifmd_data.ifi_ierrors', dropped: 'ifmd_data.ifi_iqdrops' },
    transmit: { bytes: 'ifmd_data.ifi_obytes', packets: 'ifmd_data.ifi_opackets', errors: 'ifmd_data.ifi_oerrors', dropped: 'ifmd_snd_drops' },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const KernelStatistics = Layer.effect(
    SystemSamples,
    Effect.gen(function* () {
        const { ffi, lib, native, refused, machRefused } = yield* DarwinFfi;
        const { ifmibdata, vm_statistics64: vm, proc_taskinfo: taskinfo, proc_fdinfo: fdinfo } = sdk.structs;
        const [decodeInterface, decodeStatistics, decodeTask] = yield* Effect.all([decoder(ifmibdata.fields), decoder(vm.fields), decoder(taskinfo.fields)]);
        const { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT, IFMIB_IFDATA, IFDATA_GENERAL, IFF_UP, IFF_RUNNING, HOST_VM_INFO64, HOST_VM_INFO64_COUNT, PROC_PIDLISTFDS, PROC_PIDTASKINFO } = sdk.constants;
        const page = Number(ffi.getUint64(lib.getSymbol('vm_kernel_page_size')));
        const host = yield* Effect.acquireRelease(Effect.sync(native.mach_host_self), (port) => Effect.sync(() => native.mach_port_deallocate(ffi.getUint32(lib.getSymbol('mach_task_self_')), port)));
        const running = IFF_UP | IFF_RUNNING;
        const sysctl = <Into extends Int32Array | Buffer>(mib: Int32Array, into: Into) =>
            Effect.suspend(() => (native.sysctl(mib, mib.length, into, BigUint64Array.of(BigInt(into.byteLength)), null, 0n) === 0 ? Effect.succeed(into) : refused({ module: SystemSamples.key, method: 'interfaces', syscall: 'sysctl', pathOrDescriptor: mib.join('.') })));
        const readInterface = (record: Buffer) => {
            const values = decodeInterface(record);
            return (Number(values.ifmd_flags) & running) === running ? Result.succeed({ name: text(record, ifmibdata.text.ifmd_name), traffic: Record.map(TRAFFIC, (role) => Record.map(role, (name) => Number(values[name]))) }) : Result.failVoid;
        };
        const interfaces = Effect.gen(function* () {
            const [rows = 0] = yield* sysctl(Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT), new Int32Array(1));
            return yield* Effect.filterMapEffect(
                Array.makeBy(rows, (row) => Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, row + 1, IFDATA_GENERAL)),
                flow(
                    (mib: Int32Array) => sysctl(mib, Buffer.alloc(ifmibdata.size)),
                    Effect.map(readInterface),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                ),
            );
        });
        const memory = Effect.suspend(() => {
            const statistics = Buffer.alloc(vm.size);
            const code = native.host_statistics64(host, HOST_VM_INFO64, statistics, Uint32Array.of(HOST_VM_INFO64_COUNT));
            const { wire_count: wired, purgeable_count: purgeable, compressor_page_count: compressor, internal_page_count: internal, faults, pageins, pageouts, swapins, swapouts } = Record.map(decodeStatistics(statistics), Number);
            return code === 0 ? Effect.succeed({ used: (internal - purgeable + wired + compressor) * page, faults, pageins, pageouts, swapins, swapouts }) : machRefused({ module: SystemSamples.key, method: 'memory', syscall: 'host_statistics64' }, code);
        });
        const task = Effect.suspend(() => {
            const call = { module: SystemSamples.key, method: 'task', syscall: 'proc_pidinfo', pathOrDescriptor: process.pid };
            const info = Buffer.alloc(taskinfo.size);
            if (native.proc_pidinfo(process.pid, PROC_PIDTASKINFO, 0n, info, info.length) !== info.length) {
                return refused(call);
            }
            const needed = native.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, null, 0);
            if (needed <= 0) {
                return refused(call);
            }
            const descriptors = Buffer.alloc(needed);
            const held = native.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, descriptors, descriptors.length);
            const { pti_virtual_size: virtual, pti_threadnum: threads } = Record.map(decodeTask(info), Number);
            return held > 0 ? Effect.succeed({ virtual, threads, descriptors: held / fdinfo.size }) : refused(call);
        });
        return { interfaces, memory, task };
    }),
).pipe(Layer.provide(DarwinFfi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { KernelStatistics };
