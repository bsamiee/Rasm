import { Sample } from '@rasm/nx/benchmark/sample';
import { NxError } from '@rasm/nx/errors';
import { GraphSession } from '@rasm/testing/nx/graph-session';
import { Hyperfine } from '@rasm/testing/nx/hyperfine';
import { Array, Effect, Option, Record } from 'effect';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import { runProfile } from '#/runs';

// --- [COMPOSITION] ---------------------------------------------------------------------

const graphSuite = {
    name: 'graph',
    run: Effect.fnUntraced(function* ({ mode, profileDir }: Pick<Context, 'workspaceRoot' | 'mode' | 'profileDir'>) {
        const measure = Effect.fnUntraced(function* (daemon: 'true' | 'false', runs: 'cold' | 'warm') {
            const label = `graph:${daemon === 'true' ? 'daemon' : 'nodaemon'}-${runs}`;
            const session = yield* GraphSession.open(daemon);
            const warm = runs === 'warm';
            yield* Effect.when(session.showProjects(), Effect.succeed(warm));
            const warmPid = yield* session.daemonPid().pipe(Effect.when(Effect.succeed(daemon === 'true' && warm)));
            const prepared = yield* GraphSession.prepare.pipe(Effect.when(Effect.succeed(!warm)));
            const result = yield* Hyperfine.run({
                args: ['show', 'projects', '--json'],
                runs: runProfile(mode)[runs],
                variables: session.variables,
                ...Option.match(prepared, { onSome: (command) => ({ prepared: command }), onNone: () => ({}) }),
                ...(profileDir !== undefined && { profileDir }),
                label,
                verify: (stdout) => GraphSession.decodeProjects(stdout).pipe(Effect.map(GraphSession.digest)),
                beforeDiagnostic: Effect.fnUntraced(function* (variables: Record.ReadonlyRecord<string, string>) {
                    const pid = yield* session.daemonPid().pipe(Effect.when(Effect.succeed(daemon === 'true' && warm)));
                    yield* Effect.when(NxError.of({ _tag: 'Refused', detail: 'warm daemon restarted during measurement' }, label), Effect.succeed(Option.isSome(warmPid) && !Option.makeEquivalence<number>((left, right) => left === right)(warmPid, pid)));
                    // Only the diagnostic warm-up restarts the daemon with V8 profiling enabled.
                    yield* session.reset().pipe(Effect.andThen(session.showProjects(variables)), Effect.when(Effect.succeed(mode === 'profile' && daemon === 'true' && warm)));
                }),
                afterDiagnostic: session.reset().pipe(Effect.asVoid),
            });
            const projects = yield* session.projectNames();
            yield* Effect.filterOrFail(
                Effect.succeed(result.digest),
                (actual) => actual === GraphSession.digest(projects),
                (actual) => NxError.of({ _tag: 'Mismatch', field: 'project-list', expected: GraphSession.digest(projects), actual }, label),
            );
            yield* Effect.when(NxError.of({ _tag: 'Missing', expected: 'cold daemon process profile' }, label), Effect.succeed(daemon === 'true' && !warm && !result.profileRoles.includes('daemon')));
            const { jsWallClockMs, gcTotalMs, eldP99Ms } = result.timingsMs;
            const benchmark: BenchmarkEntry = {
                name: label,
                digest: result.digest,
                metrics: Hyperfine.metrics(result, {
                    js_wall_clock_ms: { samples: [jsWallClockMs], unit: 'ms', budget: 'ceiling' },
                    gc_total_ms: { samples: [gcTotalMs], unit: 'ms', budget: 'ceiling' },
                    eld_p99_ms: { samples: [eldP99Ms], unit: 'ms', budget: 'ceiling' },
                    ...Record.fromEntries(Record.toEntries(result.timingsMs.pluginsCreateNodes).map(([plugin, value]) => [`create_nodes_ms:${plugin}`, { samples: [value], unit: 'ms', budget: 'ceiling' }] as const)),
                }),
            };
            return { benchmark, projectCount: projects.length, timingsMs: result.timingsMs, wallClockSamples: result.wallClockSamples };
        }, Effect.scoped);
        const pairs = yield* Effect.forEach(['false', 'true'] as const, (daemon) => Effect.all({ cold: measure(daemon, 'cold'), warm: measure(daemon, 'warm') }));
        const scenarios = Array.flatMap(pairs, ({ cold, warm }) => [cold, warm]);
        const separation = pairs.map(({ cold, warm }) => ({ regime: cold.benchmark.name, comparison: Sample.of(warm.wallClockSamples).compare(Sample.of(cold.wallClockSamples)) }));
        yield* Effect.forEach(separation, ({ regime, comparison }) =>
            Effect.filterOrFail(
                Effect.succeed(comparison),
                ({ pValue, shift }) => pValue < 0.01 && shift > 0,
                () => NxError.of({ _tag: 'Refused', detail: `cold and warm graph regimes did not separate (p=${comparison.pValue}, shift=${comparison.shift})` }, regime),
            ),
        ).pipe(Effect.when(Effect.succeed(mode !== 'smoke')));
        yield* Effect.when(
            NxError.of({ _tag: 'Refused', detail: `project graph differs across daemon/cache lifecycle states: ${scenarios.map(({ benchmark, projectCount }) => `${benchmark.name}: ${projectCount} projects (${benchmark.digest})`).join(', ')}` }, 'graph'),
            Effect.succeed(Array.dedupe(scenarios.map(({ benchmark }) => benchmark.digest)).length !== 1 || Array.dedupe(scenarios.map(({ projectCount }) => projectCount)).length !== 1),
        );
        return { benchmarks: scenarios.map(({ benchmark }) => benchmark), details: { projectCount: Array.headNonEmpty(scenarios).projectCount, scenarios, separation } };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { graphSuite };
