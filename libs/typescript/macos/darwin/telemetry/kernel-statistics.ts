import { Buffer } from 'node:buffer';
import process from 'node:process';
import { DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE, NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT } from '@opentelemetry/semantic-conventions/incubating';
import { SystemStatistics } from '@rasm/telemetry/metrics/system-statistics.node';
import { ByteSize, Effect, Layer, Record, Struct } from 'effect';
import { Ffi } from '#/ffi';
import { Processes } from '#/processes';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { ifmibdata, vm_statistics64 } = sdk.structs;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInterfaces = Ffi.decodeStructs({ size: ifmibdata.size, fields: { ...ifmibdata.fields, ...ifmibdata.units.bytes } });
const decodeMemory = Ffi.decodeStruct({ ...vm_statistics64.fields, ...vm_statistics64.units.vm_kernel_page_size });

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = Effect.gen(function* () {
    const [{ ffi, functions, symbols, checkMach, sysctl }, processes] = yield* Effect.all([Ffi, Processes]);
    const { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFALLDATA, IFDATA_GENERAL, IFF_UP, IFF_RUNNING, HOST_VM_INFO64, HOST_VM_INFO64_COUNT } = sdk.constants;
    const call = Ffi.describeCall(SystemStatistics.key);
    const self = yield* processes.instance(process.pid);
    const { mach_task_self_ } = symbols;
    const task = ffi.getUint32(mach_task_self_());
    const host = yield* Effect.acquireRelease(
        Effect.sync(() => functions.mach_host_self()),
        (port) => Effect.sync(() => functions.mach_port_deallocate(task, port)),
    );
    const mib = Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFALLDATA, 0, IFDATA_GENERAL);
    const interfaces = call('interfaces', functions.sysctl, mib.join('.'));
    return {
        interfaces: Ffi.readRows(ifmibdata.size, sysctl(interfaces, mib), interfaces).pipe(
            Effect.map((rows) =>
                decodeInterfaces(rows)
                    .filter(({ ifmd_flags }) => (ifmd_flags & (IFF_UP | IFF_RUNNING)) === (IFF_UP | IFF_RUNNING))
                    .map((values) => ({
                        name: values.ifmd_name,
                        traffic: Record.map(
                            {
                                [NETWORK_IO_DIRECTION_VALUE_RECEIVE]: { bytes: 'ifmd_data.ifi_ibytes', packets: 'ifmd_data.ifi_ipackets', errors: 'ifmd_data.ifi_ierrors', drops: 'ifmd_data.ifi_iqdrops' },
                                [NETWORK_IO_DIRECTION_VALUE_TRANSMIT]: { bytes: 'ifmd_data.ifi_obytes', packets: 'ifmd_data.ifi_opackets', errors: 'ifmd_data.ifi_oerrors', drops: 'ifmd_snd_drops' },
                            } as const,
                            ({ bytes, packets, errors, drops }) => ({ bytes: ByteSize.bytes(values[bytes]), packets: Number(values[packets]), errors: Number(values[errors]), drops: Number(values[drops]) }),
                        ),
                    })),
            ),
        ),
        memory: Effect.gen(function* () {
            const statistics = Buffer.alloc(vm_statistics64.size);
            const count = Uint32Array.of(HOST_VM_INFO64_COUNT);
            const called = call('memory', functions.host_statistics64);
            yield* checkMach(called, () => functions.host_statistics64(host, HOST_VM_INFO64, statistics, count));
            yield* count[0] === HOST_VM_INFO64_COUNT ? Effect.void : Effect.fail(Ffi.invalidError(called, `wrote ${count[0]} of ${HOST_VM_INFO64_COUNT} host statistics words`));
            const values = decodeMemory(statistics);
            const used = Math.max(0, values.internal_page_count - values.purgeable_count) + values.wire_count + values.compressor_page_count;
            return { used: ByteSize.bytes(ffi.getUint64(symbols.vm_kernel_page_size()) * BigInt(used)), paging: Record.map(Struct.pick(values, ['faults', 'pageins', 'pageouts', 'swapins', 'swapouts']), Number) };
        }),
        process: Effect.all([processes.taskInfo(self), processes.descriptorCount(self), processes.resourceUsage(self)]).pipe(
            Effect.map(([info, descriptors, usage]) => ({ threads: info.pti_threadnum, virtual: info.pti_virtual_size, descriptors, disk: { [DISK_IO_DIRECTION_VALUE_READ]: usage.ri_diskio_bytesread, [DISK_IO_DIRECTION_VALUE_WRITE]: usage.ri_diskio_byteswritten } })),
        ),
    };
});

const layerNoDeps = Layer.effect(SystemStatistics, make);
const KernelStatistics = { layerNoDeps, layer: layerNoDeps.pipe(Layer.provide([Processes.layer, Ffi.layer])) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { KernelStatistics };
