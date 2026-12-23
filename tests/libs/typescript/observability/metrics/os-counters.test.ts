import { assert, it } from '@effect/vitest';
import { OsCounters } from '@rasm/metrics/os-counters';
import { ByteSize, Effect, FileSystem, Option, PlatformError, Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const unreadable = (_tag: 'NotFound' | 'PermissionDenied' | 'Unknown') => PlatformError.systemError({ _tag, module: 'FileSystem', method: 'readFileString' });

const read = (counter: 'interfaces' | 'memory' | 'process', files: Parameters<typeof FileSystem.layerNoop>[0]) =>
    Effect.gen(function* () {
        const counters = yield* OsCounters.make();
        return yield* counters[counter];
    }).pipe(Effect.provide(FileSystem.layerNoop(files)));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    {
        subject: 'the traffic of each network interface, skipping malformed rows',
        counter: 'interfaces',
        files: {
            '/proc/net/dev': [
                'Inter-|   Receive                                                |  Transmit',
                ' face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed',
                '  eth0: 9007199254740993 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0',
                '  eth1: -1 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0',
                '  bad: 1 2 3',
                '  eth2: 1 2 3 4 0 0 0 0 5 6 7 8 0 0 0 0',
            ].join('\n'),
        },
        expected: [
            { name: 'eth0', traffic: { receive: { bytes: ByteSize.bytes(2n ** 53n + 1n), packets: 11, errors: 12, dropped: 13 }, transmit: { bytes: ByteSize.bytes(912), packets: 21, errors: 22, dropped: 23 } } },
            { name: 'eth2', traffic: { receive: { bytes: ByteSize.bytes(1), packets: 2, errors: 3, dropped: 4 }, transmit: { bytes: ByteSize.bytes(5), packets: 6, errors: 7, dropped: 8 } } },
        ],
    },
    { subject: 'the paging of the system', counter: 'memory', files: { '/proc/vmstat': 'nr_free_pages 66\npgpgin 22\npgpgout 33\npswpin 44\npswpout 55\npgfault 101\n' }, expected: { paging: { faults: 101, pageins: 22, pageouts: 33, swapins: 44, swapouts: 55 } } },
    { subject: 'available memory from /proc/meminfo', counter: 'memory', files: { '/proc/meminfo': 'MemTotal:       16384 kB\nMemAvailable:    4096 kB\n' }, expected: { available: ByteSize.kibibytes(4096), paging: undefined } },
    {
        subject: 'the process, sizes in kibibytes and no descriptor for the listing itself',
        counter: 'process',
        files: { '/proc/self/status': 'Name:\tnode\nVmSize:\t       8 kB\nThreads:\t17\n', '/proc/self/io': 'rchar: 1\nread_bytes: 12345\nwrite_bytes: 98765\n' },
        expected: { threads: 17, virtual: ByteSize.bytes(8192), descriptors: 2, disk: { read: ByteSize.bytes(12_345), write: ByteSize.bytes(98_765) } },
    },
    { subject: 'no network interface without its file', counter: 'interfaces', files: {}, expected: [] },
    { subject: 'no paging without its file', counter: 'memory', files: {}, expected: { paging: undefined } },
    { subject: 'the open descriptors alone without the other process files', counter: 'process', files: {}, expected: { descriptors: 2, disk: undefined } },
] as const)(
    'reads $subject',
    Effect.fnUntraced(function* ({ counter, files, expected }) {
        const contents = new Map(Object.entries(files));
        const actual = yield* read(counter, { readFileString: (path) => Effect.fromOption(Option.fromUndefinedOr(contents.get(path)), () => unreadable('NotFound')), readDirectory: () => Effect.succeed(['0', '1', '2']) });
        assert.deepStrictEqual<unknown>(actual, expected);
    }),
);

it.effect.each(['PermissionDenied', 'Unknown'] as const)(
    'distinguishes an absent interface list from %s',
    Effect.fnUntraced(function* (reason) {
        const error = unreadable(reason);
        const actual = yield* Effect.result(read('interfaces', { readFileString: () => Effect.fail(error) }));
        assert.deepStrictEqual<unknown>(actual, reason === 'PermissionDenied' ? Result.succeed([]) : Result.fail(error));
    }),
);
