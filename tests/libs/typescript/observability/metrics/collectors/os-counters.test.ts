import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { OsCounters } from '@rasm/metrics/collectors/os-counters';
import { ByteSize, Effect, FileSystem, Option, PlatformError, Result } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const unreadable = (reason: 'NotFound' | 'PermissionDenied' | 'Unknown') => Effect.fail(PlatformError.systemError({ _tag: reason, module: 'FileSystem', method: 'readFileString' }));

const read = (counter: 'interfaces' | 'memory' | 'process', files: Parameters<typeof FileSystem.layerNoop>[0]) =>
    Effect.gen(function* () {
        const counters = yield* OsCounters.make;
        return yield* counters[counter] ?? Effect.die(counter);
    }).pipe(Effect.provide(FileSystem.layerNoop(files)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    {
        subject: 'the traffic of each network interface, skipping malformed rows',
        counter: 'interfaces',
        files: {
            '/proc/net/dev': [
                'Inter-|   Receive                                                |  Transmit',
                ' face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed',
                '  eth0: 12345678901234 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0',
                '  eth1: -1 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0',
                '  eth2: 1 2 3',
            ].join('\n'),
        },
        expected: [{ name: 'eth0', traffic: { receive: { bytes: ByteSize.bytes(12_345_678_901_234n), packets: 11, errors: 12, dropped: 13 }, transmit: { bytes: ByteSize.bytes(912), packets: 21, errors: 22, dropped: 23 } } }],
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
        const actual = yield* read(counter, { readFileString: (path) => Effect.fromNullishOr(contents.get(path)).pipe(Effect.catch(() => unreadable('NotFound'))), readDirectory: () => Effect.succeed(['0', '1', '2']) });
        assert.deepStrictEqual<unknown>(actual, expected);
    }),
);

it.effect.each([
    { reason: 'PermissionDenied', answer: 'no interfaces', expected: Result.succeed([]) },
    { reason: 'Unknown', answer: 'the failure', expected: unreadable('Unknown').pipe(Effect.result, Effect.runSync) },
] as const)(
    'answers $answer when a read fails with $reason',
    Effect.fnUntraced(function* ({ reason, expected }) {
        assert.deepStrictEqual<unknown>(yield* Effect.result(read('interfaces', { readFileString: () => unreadable(reason) })), expected);
    }),
);

it.effect(
    'resolves an explicit OsCounters service before falling back to Linux procfs',
    Effect.fnUntraced(function* () {
        const explicit: OsCounters['Service'] = { memory: Effect.succeed({ used: ByteSize.bytes(512) }) };
        const [fromExplicit, fromLinux, fromOtherHost, withoutFs] = yield* Effect.all([
            OsCounters.resolve(false).pipe(Effect.provideService(OsCounters, explicit)),
            OsCounters.resolve(true).pipe(Effect.provide(FileSystem.layerNoop({}))),
            OsCounters.resolve(false).pipe(Effect.provide(FileSystem.layerNoop({}))),
            OsCounters.resolve(true),
        ]);
        assertSome(fromExplicit, explicit);
        assert.isTrue(Option.exists(fromLinux, ({ memory }) => memory !== undefined));
        assertNone(fromOtherHost);
        assertNone(withoutFs);
    }),
);
