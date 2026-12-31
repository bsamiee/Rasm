import { Buffer } from 'node:buffer';
import { once } from 'node:events';
import { open } from 'node:fs/promises';
import { connect, createServer } from 'node:net';
import { totalmem } from 'node:os';
import process from 'node:process';
import { text } from 'node:stream/consumers';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { Processes } from '@rasm/darwin/processes';
import { sdk } from '@rasm/darwin/sdk';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { SystemStatistics } from '@rasm/telemetry/metrics/system-statistics.node';
import { Array, ByteSize, Effect, Layer } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const { ifmibdata, proc_fdinfo, proc_taskinfo, rusage_info_v6, vm_statistics64 } = sdk.structs;

// --- [FIXTURES] ------------------------------------------------------------------------

const PAGE_SIZE = BigUint64Array.of(4096n);
const SENT = 2 ** 20;
const TASK = Uint32Array.of(259);

const exchanged = Effect.scoped(
    Effect.gen(function* () {
        const server = yield* Effect.acquireDisposable(
            Effect.sync(() =>
                createServer((socket) => {
                    socket.end('x'.repeat(SENT));
                }).listen(0, '127.0.0.1'),
            ),
        );
        yield* Effect.promise((signal) => once(server, 'listening', { signal }));
        const address = server.address();
        const received = yield* Effect.promise(() => text(connect(typeof address === 'object' && address !== null ? address.port : 0, '127.0.0.1')));
        assert.strictEqual(received.length, SENT);
    }),
);

// --- [TESTS] ---------------------------------------------------------------------------

layer(KernelStatistics.layer, { excludeTestServices: true })('KernelStatistics of the kernel', (suite) => {
    suite.effect(
        'counts what this process sends over loopback, opens and holds',
        Effect.fnUntraced(function* () {
            const { interfaces, memory, process: own } = yield* SystemStatistics;
            const read = Effect.all({ loopback: Effect.flatMap(interfaces, (listed) => Effect.fromOption(Array.findFirst(listed, ({ name }) => name === 'lo0'))), own });
            const before = yield* read;
            yield* exchanged;
            const files = yield* Effect.forEach(Array.range(1, 5), () => Effect.acquireDisposable(Effect.promise(() => open('/dev/null'))));
            const after = yield* read;
            const byteGrowth = (direction: 'receive' | 'transmit') => after.loopback.traffic[direction].bytes - before.loopback.traffic[direction].bytes;
            assert.isAtLeast(Number(byteGrowth('receive')), SENT);
            assert.isAtLeast(Number(byteGrowth('transmit')), SENT);
            assert.strictEqual(Number(after.own.descriptors) - Number(before.own.descriptors), files.length);
            const { used } = yield* memory;
            assert.isTrue(Number(used) > process.memoryUsage().rss && Number(used) < totalmem());
        }),
    );
});

layer(Layer.mergeAll(KernelStatistics.layer, Ffi.layer))('KernelStatistics of a scripted kernel', (suite) => {
    suite.effect.each([
        { name: 'internal pages less purgeable, with wired and compressed ones', internal: 27, purgeable: 6, wired: 11, compressed: 5, used: 151_552n },
        { name: 'wired and compressed pages when more are purgeable than internal', internal: 4, purgeable: 10, wired: 3, compressed: 2, used: 20_480n },
    ])(
        'counts as used the bytes of $name',
        Effect.fnUntraced(function* ({ internal, purgeable, wired, compressed, used }) {
            const { ffi, functions, symbols } = yield* Ffi;
            const { fields, units } = vm_statistics64;
            const pages = units.vm_kernel_page_size;
            vi.spyOn(symbols, 'vm_kernel_page_size').mockReturnValue(ffi.getRawPointer(PAGE_SIZE));
            vi.spyOn(functions, 'host_statistics64').mockImplementation((_host, flavor, statistics, count) => {
                assert.strictEqual(flavor, sdk.constants.HOST_VM_INFO64);
                assert.deepStrictEqual(count, Uint32Array.of(sdk.constants.HOST_VM_INFO64_COUNT));
                assertInstanceOf(statistics, Buffer);
                statistics.writeUInt32LE(internal, pages.internal_page_count.offset);
                statistics.writeUInt32LE(purgeable, pages.purgeable_count.offset);
                statistics.writeUInt32LE(wired, pages.wire_count.offset);
                statistics.writeUInt32LE(compressed, pages.compressor_page_count.offset);
                statistics.writeBigUInt64LE(101n, fields.faults.offset);
                statistics.writeBigUInt64LE(23n, fields.pageins.offset);
                statistics.writeBigUInt64LE(37n, fields.pageouts.offset);
                statistics.writeBigUInt64LE(17n, fields.swapins.offset);
                statistics.writeBigUInt64LE(41n, fields.swapouts.offset);
                return 0;
            });
            assert.deepStrictEqual(yield* SystemStatistics.use(({ memory }) => memory), { used: ByteSize.bytes(used), paging: { faults: 101, pageins: 23, pageouts: 37, swapins: 17, swapouts: 41 } });
        }),
    );

    suite.effect(
        'returns its host port to the task when its scope closes',
        Effect.fnUntraced(function* () {
            const { ffi, functions, symbols } = yield* Ffi;
            vi.spyOn(symbols, 'mach_task_self_').mockReturnValue(ffi.getRawPointer(TASK));
            vi.spyOn(functions, 'mach_host_self').mockReturnValue(2563);
            const returned = vi.spyOn(functions, 'mach_port_deallocate').mockReturnValue(0);
            yield* KernelStatistics.layerNoDeps.pipe(Layer.provide(Processes.layer), Layer.fresh, Layer.build, Effect.scoped);
            assert.deepStrictEqual(returned.mock.calls, [[259, 2563]]);
        }),
    );

    suite.effect(
        'reads the traffic of each interface both up and running from one table of the kernel',
        Effect.fnUntraced(function* () {
            const { functions } = yield* Ffi;
            const { size, fields, units } = ifmibdata;
            const described = (name: string, flags: number) => {
                const row = Buffer.alloc(size);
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
                return row;
            };
            const table = Buffer.concat([described('utun0', 0x01), described('en1', 0x40), Buffer.alloc(size), described('en0', 0x41)]);
            const sysctlSpy = vi.spyOn(functions, 'sysctl').mockImplementation((mib, _size, area, length) => {
                assert.deepStrictEqual(mib, Int32Array.of(4, 18, 0, 3, 0, 1));
                assertInstanceOf(length, BigUint64Array);
                length.set([BigInt(table.length)]);
                table.copy(area instanceof Buffer ? area : Buffer.alloc(0));
                return 0;
            });
            assert.deepStrictEqual(yield* SystemStatistics.use(({ interfaces }) => interfaces), [{ name: 'en0', traffic: { receive: { bytes: ByteSize.bytes(1200n), packets: 10, errors: 1, drops: 2 }, transmit: { bytes: ByteSize.bytes(3400n), packets: 20, errors: 3, drops: 4 } } }]);
            assert.strictEqual(sysctlSpy.mock.calls.length, 2);
        }),
    );

    suite.effect(
        'reads the counters of its own process, asking the kernel once for each and once whether it still runs',
        Effect.fnUntraced(function* () {
            const { functions } = yield* Ffi;
            const verified = vi.spyOn(functions, 'sysctl');
            const readInfo = vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, info) => {
                const task = info ?? Buffer.alloc(proc_taskinfo.size);
                assertInstanceOf(task, Buffer);
                task.writeInt32LE(7, proc_taskinfo.fields.pti_threadnum.offset);
                task.writeBigUInt64LE(8192n, proc_taskinfo.units.bytes.pti_virtual_size.offset);
                return flavor === sdk.constants.PROC_PIDTASKINFO ? proc_taskinfo.size : 19 * proc_fdinfo.size;
            });
            const used = vi.spyOn(functions, 'proc_pid_rusage').mockImplementation((_pid, _flavor, usage) => {
                assertInstanceOf(usage, Buffer);
                usage.writeBigUInt64LE(500n, rusage_info_v6.units.bytes.ri_diskio_bytesread.offset);
                usage.writeBigUInt64LE(900n, rusage_info_v6.units.bytes.ri_diskio_byteswritten.offset);
                return 0;
            });
            assert.deepStrictEqual(yield* SystemStatistics.use((statistics) => statistics.process), { threads: 7, virtual: ByteSize.bytes(8192n), descriptors: 19, disk: { read: ByteSize.bytes(500n), write: ByteSize.bytes(900n) } });
            assert.deepStrictEqual(
                readInfo.mock.calls.map(([, flavor, , info]) => [flavor, info === null]),
                [
                    [sdk.constants.PROC_PIDTASKINFO, false],
                    [sdk.constants.PROC_PIDLISTFDS, true],
                    [sdk.constants.PROC_PIDLISTFDS, false],
                ],
            );
            assert.deepStrictEqual([used.mock.calls.length, verified.mock.calls.length], [1, 3]);
        }),
    );
});
