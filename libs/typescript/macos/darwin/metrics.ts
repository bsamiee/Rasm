import { Buffer } from 'node:buffer';
import process from 'node:process';
import { SystemSamples } from '@rasm/telemetry/system-samples';
import { Array, ByteSize, Effect, flow, Layer, PlatformError, Record, Result } from 'effect';
import { DarwinFfi, decoder, scopedStack, text } from '#/ffi';
import { Processes } from '#/processes';
import { sdk } from '#/sdk';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRAFFIC = {
    receive: { bytes: 'ifmd_data.ifi_ibytes', packets: 'ifmd_data.ifi_ipackets', errors: 'ifmd_data.ifi_ierrors', dropped: 'ifmd_data.ifi_iqdrops' },
    transmit: { bytes: 'ifmd_data.ifi_obytes', packets: 'ifmd_data.ifi_opackets', errors: 'ifmd_data.ifi_oerrors', dropped: 'ifmd_snd_drops' },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const KernelStatistics = Layer.effect(
    SystemSamples,
    Effect.gen(function* () {
        const [{ ffi, lib, native, refused, machRefused }, processes] = yield* Effect.all([DarwinFfi, Processes]);
        const { ifmibdata, vm_statistics64: vm, proc_taskinfo: taskinfo, proc_fdinfo: fdinfo } = sdk.structs;
        const decodeInterface = decoder(ifmibdata.fields);
        const decodeTraffic = decoder(ifmibdata.units.bytes);
        const decodeStatistics = decoder(vm.fields);
        const decodePages = decoder(vm.units.vm_kernel_page_size);
        const decodeTask = decoder(taskinfo.fields);
        const decodeSizes = decoder(taskinfo.units.bytes);
        const { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT, IFMIB_IFDATA, IFDATA_GENERAL, IFF_UP, IFF_RUNNING, HOST_VM_INFO64, HOST_VM_INFO64_COUNT, PROC_PIDLISTFDS, PROC_PIDTASKINFO } = sdk.constants;
        const self = yield* processes.instance(process.pid);
        const page = ByteSize.bytes(ffi.getUint64(lib.getSymbol('vm_kernel_page_size')));
        const owned = yield* scopedStack;
        const machTask = ffi.getUint32(lib.getSymbol('mach_task_self_'));
        const host = owned.adopt(native.mach_host_self(), (port) => {
            native.mach_port_deallocate(machTask, port);
        });
        const running = IFF_UP | IFF_RUNNING;
        const sysctl = <Into extends Int32Array | Buffer>(mib: Int32Array, into: Into) =>
            Effect.suspend(() => (native.sysctl(mib, mib.length, into, BigUint64Array.of(BigInt(into.byteLength)), null, 0n) === 0 ? Effect.succeed(into) : refused({ module: SystemSamples.key, method: 'interfaces', syscall: 'sysctl', pathOrDescriptor: mib.join('.') })));
        const readInterface = (record: Buffer) => {
            const values = decodeInterface(record);
            if ((values.ifmd_flags & running) !== running) {
                return Result.failVoid;
            }
            const sizes = decodeTraffic(record);
            return Result.succeed({
                name: text(record, ifmibdata.text.ifmd_name),
                traffic: Record.map(TRAFFIC, ({ bytes, packets, errors, dropped }) => ({
                    bytes: ByteSize.bytes(sizes[bytes]),
                    packets: Number(values[packets]),
                    errors: Number(values[errors]),
                    dropped: Number(values[dropped]),
                })),
            });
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
        const memory = Effect.gen(function* () {
            const call = { module: SystemSamples.key, method: 'memory', syscall: 'host_statistics64' };
            const statistics = Buffer.alloc(vm.size);
            const code = native.host_statistics64(host, HOST_VM_INFO64, statistics, Uint32Array.of(HOST_VM_INFO64_COUNT));
            if (code !== 0) {
                return yield* machRefused(call, code);
            }
            const { wire_count: wired, purgeable_count: purgeable, compressor_page_count: compressor, internal_page_count: internal } = decodePages(statistics);
            const pages = internal - purgeable + wired + compressor;
            const used = yield* Effect.fromOption(ByteSize.times(page, pages), () => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `${pages} pages in use` }));
            return { used, ...Record.map(decodeStatistics(statistics), Number) };
        });
        const task = Effect.gen(function* () {
            const call = { module: SystemSamples.key, method: 'task', syscall: 'proc_pidinfo', pathOrDescriptor: process.pid };
            const info = Buffer.alloc(taskinfo.size);
            if (native.proc_pidinfo(process.pid, PROC_PIDTASKINFO, 0n, info, info.length) !== info.length) {
                return yield* refused(call);
            }
            const needed = native.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, null, 0);
            if (needed <= 0) {
                return yield* refused(call);
            }
            const descriptors = Buffer.alloc(needed);
            const held = native.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, descriptors, descriptors.length);
            if (held <= 0) {
                return yield* refused(call);
            }
            const usage = yield* processes.resourceUsage(self);
            return {
                threads: decodeTask(info).pti_threadnum,
                virtual: ByteSize.bytes(decodeSizes(info).pti_virtual_size),
                footprint: usage.ri_phys_footprint,
                descriptors: held / fdinfo.size,
                disk: { read: usage.ri_diskio_bytesread, write: usage.ri_diskio_byteswritten },
            };
        });
        return { interfaces, memory, task };
    }),
).pipe(Layer.provide([DarwinFfi.layer, Processes.layer]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { KernelStatistics };
