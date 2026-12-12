import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { readOptional } from '@rasm/nx/workspace/read-optional';
import { Array, Effect, FileSystem, Record, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const artifactFiles = (directory: string) =>
    Effect.map(readOptional.folder(directory), (files) =>
        files
            .filter((file) => file.endsWith('.json'))
            .toSorted()
            .map((file) => join(directory, file)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Artifacts = {
    capture: Effect.fnUntraced(function* (directory: string, { ecosystem, suite, measured }: { readonly ecosystem: string; readonly suite: string; readonly measured: Suite['benchmarks'] }) {
        const artifacts = yield* Effect.forEach(
            yield* artifactFiles(directory),
            Effect.fnUntraced(function* (file) {
                return yield* Suite.read(file).pipe(Effect.flatMap(Effect.fromOption));
            }),
        );
        const coverage = Record.map(Array.groupBy(artifacts.flatMap(Struct.get('benchmarks')), Struct.get('name')), Struct.get('length'));
        const expected = Record.map(Array.groupBy(measured, Struct.get('name')), Struct.get('length'));
        const findings = [
            ...artifacts.filter((artifact) => artifact.ecosystem !== ecosystem || (artifact.host !== undefined && (artifact.host.platform !== platform || artifact.host.arch !== arch))).map((artifact) => `${artifact.suite}: written for another ecosystem or host`),
            ...measured.flatMap(({ name, error, skipReason }) => Array.fromNullishOr(error ?? skipReason).map((reason) => `${name}: ${reason}`)),
            ...Array.union(Record.keys(coverage), Record.keys(expected))
                .filter((name) => coverage[name] !== expected[name])
                .map((name) => `${name}: measured ${expected[name] ?? 0} times, written ${coverage[name] ?? 0} times`),
        ];
        if (Array.isReadonlyArrayNonEmpty(findings)) {
            return yield* NxError.of({ _tag: 'Refused', detail: 'provider-written Suite artifacts do not cover the measured Vitest benchmark tasks', findings }, suite);
        }
        const host = artifacts[0]?.host;
        return { ...(host !== undefined && { host }), benchmarks: artifacts.flatMap((artifact) => artifact.benchmarks.map((benchmark) => ({ ...benchmark, name: `${artifact.suite} > ${benchmark.name}` }))) };
    }),
    clear: (directory: string) => FileSystem.FileSystem.use((fs) => artifactFiles(directory).pipe(Effect.flatMap(Effect.forEach((file) => fs.remove(file), { discard: true })))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Artifacts };
