import { dirname, join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { SystemStatistics } from '@rasm/telemetry/metrics/system-statistics.node';
import { ByteSize, Effect, FileSystem, Record } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const writeProc = Effect.fnUntraced(function* (files: Record.ReadonlyRecord<string, string>) {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* fs.makeTempDirectoryScoped();
    yield* Effect.forEach(Record.toEntries(files), ([path, content]) => fs.makeDirectory(dirname(join(root, path)), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(join(root, path), content))), { discard: true });
    return { fs, root, statistics: SystemStatistics.fromProc(root) };
});

// --- [TESTS] ---------------------------------------------------------------------------

suite(layer)('SystemStatistics.fromProc', (it) => {
    it.effect(
        'reads the traffic of each network interface past 2^53 bytes, skipping malformed rows',
        Effect.fnUntraced(function* () {
            const { statistics } = yield* writeProc({
                'net/dev': [
                    'Inter-|   Receive                                                |  Transmit',
                    ' face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed',
                    '  eth0: 9007199254740993 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0',
                    '  eth1: -1 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0',
                    '  bad: 1 2 3',
                ].join('\n'),
            });
            assert.deepStrictEqual(yield* statistics.interfaces, [{ name: 'eth0', traffic: { receive: { bytes: ByteSize.bytes(2n ** 53n + 1n), packets: 11, errors: 12, drops: 13 }, transmit: { bytes: ByteSize.bytes(912), packets: 21, errors: 22, drops: 23 } } }]);
        }),
    );

    it.effect(
        'reads available memory in kibibytes and swapped pages apart from file blocks',
        Effect.fnUntraced(function* () {
            const { statistics } = yield* writeProc({ vmstat: 'pgpgin 22\npgpgout 33\npswpin 44\npswpout 55\npgfault 101\npgmajfault 7\n', meminfo: 'MemTotal:       16384 kB\nMemAvailable:    4096 kB\n' });
            assert.deepStrictEqual(yield* statistics.memory, { available: ByteSize.kibibytes(4096), paging: { faults: 101, majorFaults: 7, swapins: 44, swapouts: 55 } });
        }),
    );

    it.effect(
        'reads its own process, leaving out the descriptor of the listing itself',
        Effect.fnUntraced(function* () {
            const { statistics } = yield* writeProc({ 'self/status': 'Name:\tnode\nVmSize:\t       8 kB\nThreads:\t17\n', 'self/io': 'rchar: 1\nread_bytes: 12345\nwrite_bytes: 98765\n', 'self/fd/0': '', 'self/fd/1': '', 'self/fd/2': '' });
            assert.deepStrictEqual(yield* statistics.process, { threads: 17, virtual: ByteSize.bytes(8192), descriptors: 2, disk: { read: ByteSize.bytes(12_345), write: ByteSize.bytes(98_765) } });
        }),
    );

    it.effect(
        'has no statistic where its file is absent or denied, and fails on one it cannot read',
        Effect.fnUntraced(function* () {
            const { fs, root, statistics } = yield* writeProc({});
            assert.deepStrictEqual(yield* Effect.all([statistics.interfaces, statistics.memory, statistics.process]), [[], { paging: undefined }, { descriptors: undefined, disk: undefined }]);
            yield* fs.writeFileString(join(root, 'vmstat'), 'pgfault 101\n', { mode: 0o200 });
            assert.deepStrictEqual(yield* statistics.memory, { paging: undefined });
            yield* fs.makeDirectory(join(root, 'net', 'dev'), { recursive: true });
            assert.include((yield* Effect.flip(statistics.interfaces)).reason, { _tag: 'BadResource', method: 'interfaces', pathOrDescriptor: join(root, 'net', 'dev') });
        }),
    );
});
