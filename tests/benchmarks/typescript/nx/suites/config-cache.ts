import { NxError } from '@rasm/nx/errors';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { Invalidation } from '@rasm/testing/nx/invalidation';
import { Array, Effect, FileSystem, Order, Record, Struct } from 'effect';
import { filterAffected } from 'nx/src/project-graph/affected/affected-project-graph';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONFIG_FILES = {
    typescript: { project: '@rasm/nx', file: 'libs/typescript/developer/nx/package.json' },
    rust: { project: 'rasm_telemetry', file: 'libs/rust/runtime/telemetry/Cargo.toml' },
    dotnet: { project: 'Rasm.Telemetry.Api', file: 'libs/dotnet/runtime/Rasm.Telemetry.Api/Rasm.Telemetry.Api.csproj' },
    python: { project: 'rasm-telemetry', file: 'libs/python/runtime/telemetry/pyproject.toml' },
    swift: { project: 'NxSwift', file: 'products/developer/nx/swift/analyzer/Package.swift' },
    cpp: { project: 'rasm-denoising', file: 'libs/cpp/graphics/denoising/CMakeLists.txt' },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const configCache = Effect.fnUntraced(function* ({ graph, nxJson }: Context) {
    const fs = yield* FileSystem.FileSystem;
    const probes = yield* Effect.forEach(
        Record.toEntries(CONFIG_FILES),
        Effect.fnUntraced(function* ([ecosystem, { project, file }]) {
            yield* fs.exists(file).pipe(
                Effect.filterOrFail(
                    (exists) => exists && project in graph.nodes,
                    () => NxError.of({ _tag: 'Missing', expected: `${project}: ${file}` }, 'cache:config'),
                ),
            );
            const affected = yield* Effect.tryPromise({ try: () => filterAffected(graph, calculateFileChanges([file], { files: [file] }), nxJson), catch: NxError.from({ _tag: 'Unavailable' }, file) });
            const allowedProjects = Record.keys(affected.nodes).toSorted(Order.String);
            if (!allowedProjects.includes(project)) {
                return yield* NxError.of({ _tag: 'Missing', expected: `affected owner ${project}` }, file);
            }
            return { _tag: 'SharedLib', ecosystem, project, file, allowedProjects } as const satisfies ReturnType<typeof Invalidation.select>[number];
        }),
    );
    const { results, totalFalseInvalidations } = yield* Invalidation.evaluate(graph, nxJson, probes);
    const findings = results.flatMap(({ probe, affectedTasks, falseInvalidations }) => [...Array.fromNullishOr(affectedTasks === 0 ? `${probe.file}: no affected cacheable task` : undefined), ...falseInvalidations.map(({ taskId, reason }) => `${probe.file}: ${taskId}: ${reason}`)]);
    if (Array.isReadonlyArrayNonEmpty(findings)) {
        return yield* NxError.of({ _tag: 'Refused', detail: 'configuration invalidation invariant failed', ...(Array.isReadonlyArrayNonEmpty(findings) && { findings }) }, 'cache:config');
    }
    const configurations = results.map(({ probe, ...result }) => ({ ...result, ...Struct.omit(probe, ['_tag']), _tag: 'Config' as const }));
    return {
        entry: {
            name: 'cache:configuration-matrix',
            digest: benchmarkDigest(configurations.map(({ file, affectedTasks, totalTasks }) => `${file}:${affectedTasks}/${totalTasks}`).join('\n')),
            metrics: { total_false_invalidations: { samples: [totalFalseInvalidations], budget: 'zero-tolerance' as const } },
        } satisfies BenchmarkEntry,
        configurations,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { configCache };
