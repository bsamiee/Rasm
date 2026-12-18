import { describe, expect, it } from '@effect/vitest';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { ByteSize, Effect, FileSystem, Layer, PlatformError } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const missing = (path: string, kind: 'NotFound' | 'PermissionDenied' | 'Unknown' = 'NotFound') => PlatformError.systemError({ _tag: kind, module: 'FileSystem', method: 'readFileString', pathOrDescriptor: path });

const proc = (files: Readonly<Record<string, string>>, descriptors: readonly string[] = []) =>
    Layer.effect(OsCounters, OsCounters.make).pipe(Layer.provide(Layer.succeed(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString: (path) => Effect.fromNullishOr(files[path]).pipe(Effect.mapError(() => missing(path))), readDirectory: () => Effect.succeed([...descriptors]) }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Linux procfs counters', () => {
    it.effect('reads RX and TX columns independently and discards malformed interface rows', () =>
        Effect.gen(function* () {
            const counters = yield* OsCounters;

            expect(yield* counters.interfaces ?? Effect.die('network probe missing')).toStrictEqual([{ name: 'eth0', traffic: { receive: { bytes: ByteSize.bytes(12_345_678_901_234n), packets: 11, errors: 12, dropped: 13 }, transmit: { bytes: ByteSize.bytes(912), packets: 21, errors: 22, dropped: 23 } } }]);
        }).pipe(Effect.provide(proc({ '/proc/net/dev': 'Inter-| Receive | Transmit\n face |bytes packets errs drop\n eth0: 12345678901234 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0\n broken: -1 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0\n short: 1 2 3\n' }))),
    );

    it.effect('decodes independent VM paging and process units, excluding the enumerating descriptor', () =>
        Effect.gen(function* () {
            const counters = yield* OsCounters;

            expect(yield* counters.memory ?? Effect.die('memory probe missing')).toStrictEqual({ paging: { faults: 101, pageins: 22, pageouts: 33, swapins: 44, swapouts: 55 } });
            expect(yield* counters.process ?? Effect.die('process probe missing')).toStrictEqual({ threads: 17, virtual: ByteSize.bytes(8192), descriptors: 2, disk: { read: ByteSize.bytes(12_345), write: ByteSize.bytes(98_765) } });
        }).pipe(Effect.provide(proc({ '/proc/vmstat': 'pgfault 101\npgpgin 22\npgpgout 33\npswpin 44\npswpout 55\nextra 66\n', '/proc/self/status': 'Name: fixture\nThreads:\t17\nVmSize:\t8 kB\n', '/proc/self/io': 'read_bytes: 12345\nwrite_bytes: 98765\n' }, ['0', '1', '2']))),
    );

    it.effect('returns missing data rather than fabricated zeros for absent optional proc files', () =>
        Effect.gen(function* () {
            const counters = yield* OsCounters;

            expect(yield* counters.memory ?? Effect.die('memory probe missing')).toStrictEqual({ paging: undefined });
            expect(yield* counters.process ?? Effect.die('process probe missing')).toStrictEqual({ descriptors: 0, disk: undefined });
            expect(yield* counters.interfaces ?? Effect.die('network probe missing')).toStrictEqual([]);
        }).pipe(Effect.provide(proc({}))),
    );

    it.effect.each(['PermissionDenied', 'Unknown'] as const)('handles $0 according to the proc read error contract', (kind) =>
        Effect.gen(function* () {
            const failure = missing('/proc/net/dev', kind);
            const counters = yield* OsCounters;
            const probe = counters.interfaces ?? Effect.die('network probe missing');

            expect(yield* Effect.result(probe)).toMatchObject(kind === 'PermissionDenied' ? { _tag: 'Success', success: [] } : { _tag: 'Failure', failure });
        }).pipe(Effect.provide(Layer.effect(OsCounters, OsCounters.make).pipe(Layer.provide(Layer.succeed(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString: (path) => Effect.fail(missing(path, kind)) })))))),
    );
});
