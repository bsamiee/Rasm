import { Sample } from '@rasm/nx/benchmark/sample';
import { NxError } from '@rasm/nx/errors';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { GraphSession } from '@rasm/testing/nx/graph-session';
import { Hyperfine } from '@rasm/testing/nx/hyperfine';
import { ProbeFixture } from '@rasm/testing/nx/probe';
import { Array, Effect, Order, Predicate, Record, Schema, Struct } from 'effect';
import { filterAffected } from 'nx/src/project-graph/affected/affected-project-graph';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import { runProfile } from '#/runs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHARED_FILES = {
    'affected:shared-nx': 'libs/typescript/developer/nx/plugin.ts',
    'affected:shared-python-telemetry': 'libs/python/runtime/telemetry/rasm_telemetry/_entries.py',
    'affected:shared-rust-telemetry': 'libs/rust/runtime/telemetry/lib.rs',
    'affected:shared-dotnet-telemetry': 'libs/dotnet/runtime/Rasm.Telemetry.Api/Faults.cs',
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const AffectedProjects = Schema.Array(Schema.NonEmptyString).pipe(Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureProbe = Effect.fnUntraced(function* ({ graph, nxJson, mode, profileDir }: Context, { name, file, session }: { readonly name: string; readonly file: string; readonly session: GraphSession }) {
    const expected = yield* Effect.tryPromise({
        try: () => filterAffected(graph, calculateFileChanges([file], { files: [file] }), nxJson),
        catch: NxError.from({ _tag: 'Unavailable' }, name),
    }).pipe(
        Effect.map(({ nodes }) => Record.keys(nodes).toSorted(Order.String)),
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: `affected projects for ${file}` }, name)),
    );
    const expectedDigest = benchmarkDigest(expected.join('\n'));
    const measured = yield* Hyperfine.run<never, never>({
        args: ['show', 'projects', '--affected', `--files=${file}`, '--json'],
        runs: runProfile(mode).affected,
        variables: session.variables,
        ...(profileDir !== undefined && { profileDir }),
        label: name,
        verify: (stdout) =>
            Schema.decodeEffect(AffectedProjects)(stdout).pipe(
                Effect.mapBoth({ onFailure: NxError.from({ _tag: 'Undecodable' }, name), onSuccess: (projects) => projects.toSorted(Order.String) }),
                Effect.filterOrFail(
                    (projects) => projects.length === expected.length && projects.every((project, index) => project === expected[index]),
                    (projects) => NxError.of({ _tag: 'Mismatch', field: 'affected project set', expected: expected.join(', '), actual: projects.join(', ') }, name),
                ),
                Effect.as(expectedDigest),
            ),
    });
    return {
        affectedCount: expected.length,
        projects: expected,
        file,
        meanSeconds: Sample.of(measured.wallClockSamples).mean(),
        entry: {
            name,
            digest: measured.digest,
            metrics: Hyperfine.metrics(measured, { affected_project_count: { samples: [expected.length], budget: 'ceiling' } }),
        } satisfies BenchmarkEntry,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const affectedSuite = {
    name: 'affected',
    run: Effect.fnUntraced(function* (context: Context) {
        const session = yield* GraphSession.open('false');
        yield* session.showProjects().pipe(Effect.flatMap(({ stdout }) => GraphSession.verifyProjects(Record.keys(context.graph.nodes).toSorted(Order.String))(stdout)));
        const probes = yield* ProbeFixture.select(context.graph);
        const leafProbe = yield* Array.findFirst(probes, (probe) => Predicate.isTagged(probe, 'LeafSource')).pipe(
            Effect.fromOption,
            Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: 'leaf source probe' }, 'affected')),
        );
        const leaf = yield* measureProbe(context, { name: 'affected:leaf-file', file: leafProbe.file, session });
        const shared = yield* Effect.forEach(Record.toEntries(SHARED_FILES), ([name, file]) => measureProbe(context, { name, file, session }));
        const rootConfig = yield* measureProbe(context, { name: 'affected:root-config', file: 'nx.json', session });
        const findings = [
            ...Array.fromNullishOr(leaf.projects.includes(leafProbe.project) ? undefined : `leaf does not affect its owner ${leafProbe.project}`),
            ...shared.filter(({ affectedCount }) => affectedCount <= leaf.affectedCount).map(({ file, affectedCount }) => `${file}: ${affectedCount} <= leaf ${leaf.affectedCount}`),
            ...shared.filter(({ affectedCount }) => rootConfig.affectedCount < affectedCount).map(({ file, affectedCount }) => `nx.json: ${rootConfig.affectedCount} < ${file}: ${affectedCount}`),
            ...Array.fromNullishOr(rootConfig.affectedCount === Record.size(context.graph.nodes) ? undefined : `nx.json affected ${rootConfig.affectedCount} of ${Record.size(context.graph.nodes)} projects`),
        ];
        if (Array.isReadonlyArrayNonEmpty(findings)) {
            return yield* NxError.of({ _tag: 'Refused', detail: 'affected selection invariant failed', ...(Array.isReadonlyArrayNonEmpty(findings) && { findings }) }, 'affected');
        }
        const results = [leaf, ...shared, rootConfig];
        return { benchmarks: results.map(Struct.get('entry')), details: results.map((result) => Struct.omit(result, ['entry'])) };
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { affectedSuite };
