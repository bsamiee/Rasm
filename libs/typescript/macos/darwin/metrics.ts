import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import process from 'node:process';
import { SystemSamples, TelemetryError } from '@rasm/telemetry/system';
import { Array, Effect, Layer, Record, Result, Schema, Struct } from 'effect';
import { DarwinFfi } from '#/ffi';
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
        const { ffi, lib, native, errno, refused, machRefused } = yield* DarwinFfi;
        const readers = { i8: ffi.getInt8, u8: ffi.getUint8, i16: ffi.getInt16, u16: ffi.getUint16, i32: ffi.getInt32, u32: ffi.getUint32, i64: ffi.getInt64, u64: ffi.getUint64, f32: ffi.getFloat32, f64: ffi.getFloat64 } as const;
        const Field = Schema.Struct({ offset: Schema.Int, type: Schema.Literals(Struct.keys(readers)) });
        const decodeFields = <const Name extends string>(fields: Record.ReadonlyRecord<Name, unknown>) => Schema.decodeUnknownEffect(Schema.Struct(Record.map(fields, () => Field)))(fields).pipe(Effect.orDie);
        const read = (record: Uint8Array, { offset, type }: typeof Field.Type) => Number(readers[type](ffi.getRawPointer(record), offset));
        const { ifmibdata, vm_statistics64: vm, proc_taskinfo: taskinfo, proc_fdinfo: fdinfo } = sdk.structs;
        const [interfaceFields, statisticsFields, taskFields] = yield* Effect.all([decodeFields(Struct.omit(ifmibdata.fields, ['ifmd_name'])), decodeFields(vm.fields), decodeFields(taskinfo.fields)]);
        const traffic = Record.map(TRAFFIC, (role) => Record.map(role, (name) => interfaceFields[name]));
        const readTraffic = (record: Uint8Array) => Record.map(traffic, (role) => Record.map(role, (field) => read(record, field)));
        const label = ifmibdata.fields.ifmd_name;
        const { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT, IFMIB_IFDATA, IFDATA_GENERAL, IFF_UP, IFF_RUNNING, HOST_VM_INFO64, HOST_VM_INFO64_COUNT, PROC_PIDLISTFDS, PROC_PIDTASKINFO } = sdk.constants;
        const page = Number(ffi.getUint64(lib.getSymbol('vm_kernel_page_size')));
        const host = yield* Effect.acquireRelease(Effect.sync(native.mach_host_self), (port) => Effect.sync(() => native.mach_port_deallocate(ffi.getUint32(lib.getSymbol('mach_task_self_')), port)));
        const running = IFF_UP | IFF_RUNNING;
        const failed = (mib: Int32Array, code: number) => refused({ module: SystemSamples.key, method: 'interfaces', syscall: 'sysctl', pathOrDescriptor: mib.join('.') }, code);
        const interfaces = Effect.suspend(() => {
            const length = new BigUint64Array(1);
            const count = new Int32Array(1);
            const record = Buffer.alloc(ifmibdata.size);
            const sysctl = (mib: Int32Array, into: Int32Array | Buffer) => {
                length[0] = BigInt(into.byteLength);
                return native.sysctl(mib, mib.length, into, length, null, 0n) === 0 ? 0 : errno();
            };
            const system = Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT);
            const listed = sysctl(system, count);
            const [rows = 0] = count;
            return listed === 0
                ? Effect.filterMapEffect(
                      Array.makeBy(rows, (row) => row + 1),
                      (row) => {
                          const mib = Int32Array.of(CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, row, IFDATA_GENERAL);
                          const code = sysctl(mib, record);
                          const name = record.subarray(label.offset, label.offset + label.size);
                          const end = name.indexOf(0);
                          return code === 0 || code === constants.errno.ENOENT
                              ? Effect.succeed(code === 0 && (read(record, interfaceFields.ifmd_flags) & running) === running ? Result.succeed({ name: name.subarray(0, end === -1 ? name.length : end).toString(), traffic: readTraffic(record) }) : Result.failVoid)
                              : failed(mib, code);
                      },
                  )
                : failed(system, listed);
        }).pipe(Effect.mapError(TelemetryError.unavailable('network interface counters')));
        const memory = Effect.suspend(() => {
            const statistics = Buffer.alloc(vm.size);
            const code = native.host_statistics64(host, HOST_VM_INFO64, statistics, Uint32Array.of(HOST_VM_INFO64_COUNT));
            const { wire_count: wired, purgeable_count: purgeable, compressor_page_count: compressor, internal_page_count: internal, faults, pageins, pageouts, swapins, swapouts } = Record.map(statisticsFields, (field) => read(statistics, field));
            return code === 0 ? Effect.succeed({ used: (internal - purgeable + wired + compressor) * page, faults, pageins, pageouts, swapins, swapouts }) : machRefused({ module: SystemSamples.key, method: 'memory', syscall: 'host_statistics64' }, code);
        }).pipe(Effect.mapError(TelemetryError.unavailable('virtual memory statistics')));
        const task = Effect.suspend(() => {
            const call = { module: SystemSamples.key, method: 'task', syscall: 'proc_pidinfo' };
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
            const { pti_virtual_size: virtual, pti_csw: switches, pti_threadnum: threads } = Record.map(taskFields, (field) => read(info, field));
            return held > 0 ? Effect.succeed({ virtual, switches, threads, descriptors: held / fdinfo.size }) : refused(call);
        }).pipe(Effect.mapError(TelemetryError.unavailable(`task info of process ${process.pid}`)));
        return { interfaces, memory, task };
    }),
).pipe(Layer.provide(DarwinFfi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { KernelStatistics };
