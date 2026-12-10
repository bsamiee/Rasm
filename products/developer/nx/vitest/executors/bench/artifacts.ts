import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, FileSystem, Record, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const artifactFiles = Effect.fnUntraced(function* (directory: string) {
    const fs = yield* FileSystem.FileSystem;
    const files = yield* fs.readDirectory(directory).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    return files
        .filter((file) => file.endsWith('.json'))
        .toSorted()
        .map((file) => join(directory, file));
});

const capture = Effect.fnUntraced(function* (directory: string, suite: Suite) {
    const artifacts = yield* Effect.forEach(
        yield* artifactFiles(directory),
        Effect.fnUntraced(function* (file) {
            return yield* Suite.read(file).pipe(Effect.flatMap(Effect.fromOption));
        }),
    );
    const entries = artifacts.flatMap(({ benchmarks }) => benchmarks);
    const coverage = Record.map(Array.groupBy(entries, Struct.get('name')), Struct.get('length'));
    const expected = Record.map(Array.groupBy(suite.benchmarks, Struct.get('name')), Struct.get('length'));
    yield* NxError.of({ _tag: 'Refused', detail: 'provider-written Suite artifacts do not cover the measured Vitest benchmark tasks' }, suite.suite).pipe(
        Effect.when(
            Effect.succeed(
                artifacts.some((artifact) => artifact.ecosystem !== suite.ecosystem || (artifact.host !== undefined && (artifact.host.platform !== platform || artifact.host.arch !== arch))) ||
                    Record.keys(coverage).some((name) => coverage[name] !== expected[name]) ||
                    Record.keys(expected).some((name) => coverage[name] !== expected[name]) ||
                    entries.some(({ metrics }) => Record.isEmptyReadonlyRecord(metrics)),
            ),
        ),
    );
    return new Suite({
        ecosystem: suite.ecosystem,
        suite: suite.suite,
        host: artifacts[0]?.host ?? { platform, arch },
        benchmarks: artifacts.flatMap((artifact) => artifact.benchmarks.map((benchmark) => ({ ...benchmark, name: `${artifact.suite} > ${benchmark.name}` }))),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Artifacts = {
    capture,
    clear: (directory: string) => FileSystem.FileSystem.use((fs) => artifactFiles(directory).pipe(Effect.flatMap(Effect.forEach((file) => fs.remove(file), { discard: true })))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Artifacts };
