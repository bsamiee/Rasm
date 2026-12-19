import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { sdk } from '@rasm/darwin/sdk';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { OsCounters } from '@rasm/metrics/collectors/os-counters';
import { ByteSize, Effect, Layer, Option, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGE_SIZE = BigUint64Array.of(4096n);
const TASK = Uint32Array.of(259);
const { ifmibdata, proc_fdinfo, proc_taskinfo, rusage_info_v6, vm_statistics64 } = sdk.structs;

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(KernelStatistics.pipe(Layer.provideMerge(Layer.effect(Processes, Processes.make)), Layer.provide(Layer.mergeAll(Layer.effect(CoreFoundation, CoreFoundation.make), Layer.mock(Notifications, {}))), Layer.provideMerge(Layer.effect(Ffi, Ffi.make))))('KernelStatistics', (suite) => {
    suite.effect.each([
        { name: 'internal pages less purgeable, with wired and compressed ones', internal: 27, purgeable: 6, wired: 11, compressed: 5, used: 151_552n },
        { name: 'wired and compressed pages when more are purgeable than internal', internal: 4, purgeable: 10, wired: 3, compressed: 2, used: 20_480n },
    ])(
        'counts as used the bytes of $name',
        Effect.fnUntraced(function* ({ internal, purgeable, wired, compressed, used }) {
            const { ffi, functions, symbols } = yield* Ffi;
            const pages = vm_statistics64.units.vm_kernel_page_size;
            vi.spyOn(symbols, 'vm_kernel_page_size').mockReturnValue(ffi.getRawPointer(PAGE_SIZE));
            vi.spyOn(functions, 'host_statistics64').mockImplementation((_host, _flavor, statistics) => {
                assertInstanceOf(statistics, Buffer);
                statistics.writeUInt32LE(internal, pages.internal_page_count.offset);
                statistics.writeUInt32LE(purgeable, pages.purgeable_count.offset);
                statistics.writeUInt32LE(wired, pages.wire_count.offset);
                statistics.writeUInt32LE(compressed, pages.compressor_page_count.offset);
                return 0;
            });
            assert.deepStrictEqual((yield* OsCounters.use(({ memory }) => Effect.flatten(Effect.fromNullishOr(memory)))).used, ByteSize.bytes(used));
        }),
    );

    suite.effect(
        'reads each paging counter from its field',
        Effect.fnUntraced(function* () {
            const { functions } = yield* Ffi;
            const { fields } = vm_statistics64;
            vi.spyOn(functions, 'host_statistics64').mockImplementation((_host, flavor, statistics, count) => {
                assert.strictEqual(flavor, sdk.constants.HOST_VM_INFO64);
                assert.deepStrictEqual(count, Uint32Array.of(sdk.constants.HOST_VM_INFO64_COUNT));
                assertInstanceOf(statistics, Buffer);
                statistics.writeBigUInt64LE(101n, fields.faults.offset);
                statistics.writeBigUInt64LE(23n, fields.pageins.offset);
                statistics.writeBigUInt64LE(37n, fields.pageouts.offset);
                statistics.writeBigUInt64LE(17n, fields.swapins.offset);
                statistics.writeBigUInt64LE(41n, fields.swapouts.offset);
                return 0;
            });
            assert.deepStrictEqual((yield* OsCounters.use(({ memory }) => Effect.flatten(Effect.fromNullishOr(memory)))).paging, { faults: 101, pageins: 23, pageouts: 37, swapins: 17, swapouts: 41 });
        }),
    );

    suite.effect(
        'returns its host port to the task when its scope closes',
        Effect.fnUntraced(function* () {
            const { ffi, functions, symbols } = yield* Ffi;
            vi.spyOn(symbols, 'mach_task_self_').mockReturnValue(ffi.getRawPointer(TASK));
            vi.spyOn(functions, 'mach_host_self').mockReturnValue(2563);
            const returned = vi.spyOn(functions, 'mach_port_deallocate').mockReturnValue(0);
            yield* KernelStatistics.pipe(Layer.fresh, Layer.build, Effect.scoped);
            assert.deepStrictEqual(returned.mock.calls, [[259, 2563]]);
        }),
    );

    suite.effect(
        'reads the traffic of each interface both up and running',
        Effect.fnUntraced(function* () {
            const { ffi, functions } = yield* Ffi;
            const { fields, units } = ifmibdata;
            const described = (name: string, flags: number) => (row: Buffer) => {
                row.write(`${name}\0`, fields.ifmd_name.offset);
                row.writeUInt32LE(flags, fields.ifmd_flags.offset);
                row.writeBigUInt64LE(1200n, units.bytes['ifmd_data.ifi_ibytes'].offset);
                row.writeBigUInt64LE(10n, fields['ifmd_data.ifi_ipackets'].offset);
                row.writeBigUInt64LE(1n, fields['ifmd_data.ifi_ierrors'].offset);
                row.writeBigUInt64LE(2n, fields['ifmd_data.ifi_iqdrops'].offset);
                row.writeBigUInt64LE(3400n, units.bytes['ifmd_data.ifi_obytes'].offset);
                row.writeBigUInt64LE(20n, fields['ifmd_data.ifi_opackets'].offset);
                row.writeBigUInt64LE(3n, fields['ifmd_data.ifi_oerrors'].offset);
                row.writeUInt32LE(4, fields.ifmd_snd_drops.offset);
            };
            const answers: Record.ReadonlyRecord<string, (output: Buffer) => void> = {
                '4.18.0.1.1': (count) => {
                    count.writeInt32LE(4);
                },
                '4.18.0.2.2.1': described('utun0', 0x01),
                '4.18.0.2.3.1': described('en1', 0x40),
                '4.18.0.2.4.1': described('en0', 0x41),
            };
            vi.spyOn(functions, 'sysctl').mockImplementation((mib, size, output) => {
                assertInstanceOf(mib, Int32Array);
                assertTrue(ArrayBuffer.isView(output));
                return Option.match(Record.get(answers, mib.subarray(0, size).join('.')), {
                    onNone: () => {
                        ffi.setInt32(functions.__error(), 0, constants.errno.ENOENT);
                        return -1;
                    },
                    onSome: (answer) => {
                        answer(Buffer.from(output.buffer, output.byteOffset, output.byteLength));
                        return 0;
                    },
                });
            });
            assert.deepStrictEqual(yield* OsCounters.use(({ interfaces }) => Effect.flatten(Effect.fromNullishOr(interfaces))), [{ name: 'en0', traffic: { receive: { bytes: ByteSize.bytes(1200n), packets: 10, errors: 1, dropped: 2 }, transmit: { bytes: ByteSize.bytes(3400n), packets: 20, errors: 3, dropped: 4 } } }]);
        }),
    );

    suite.effect(
        'reads the counters of its own process',
        Effect.fnUntraced(function* () {
            const { functions } = yield* Ffi;
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, info) => {
                const task = info ?? Buffer.alloc(proc_taskinfo.size);
                assertInstanceOf(task, Buffer);
                task.writeInt32LE(7, proc_taskinfo.fields.pti_threadnum.offset);
                task.writeBigUInt64LE(8192n, proc_taskinfo.units.bytes.pti_virtual_size.offset);
                return flavor === sdk.constants.PROC_PIDTASKINFO ? proc_taskinfo.size : 19 * proc_fdinfo.size;
            });
            vi.spyOn(functions, 'proc_pid_rusage').mockImplementation((_pid, _flavor, usage) => {
                assertInstanceOf(usage, Buffer);
                usage.writeBigUInt64LE(500n, rusage_info_v6.units.bytes.ri_diskio_bytesread.offset);
                usage.writeBigUInt64LE(900n, rusage_info_v6.units.bytes.ri_diskio_byteswritten.offset);
                return 0;
            });
            assert.deepStrictEqual(yield* OsCounters.use(({ process }) => Effect.flatten(Effect.fromNullishOr(process))), { threads: 7, virtual: ByteSize.bytes(8192n), descriptors: 19, disk: { read: ByteSize.bytes(500n), write: ByteSize.bytes(900n) } });
        }),
    );
});
