import { join } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { searchForWorkspaceRoot } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const THRESHOLDS = { alpha: 0.05, minDeltaRatio: 0.08, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.05, allocToleranceBytes: 4_194_304 };
const ROLES = {
    gated: { diagnostic: false, updateBaseline: false },
    update: { diagnostic: false, updateBaseline: true },
    diagnostic: { diagnostic: true, updateBaseline: false },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const BenchCli = {
    run: <const Name extends string, const Mode extends string, E, R>({
        name,
        description,
        ecosystem,
        project,
        suites,
        modes,
        measure,
    }: {
        readonly name: string;
        readonly description: string;
        readonly ecosystem: string;
        readonly project: string;
        readonly suites: readonly [Name, ...Name[]];
        readonly modes: { readonly [M in Mode | 'default']: keyof typeof ROLES };
        readonly measure: (context: { readonly workspace: string; readonly suite: Name; readonly mode: Mode | 'default' }) => Effect.Effect<(typeof Suite.Encoded)['benchmarks'], E, R>;
    }) => {
        const workspace = searchForWorkspaceRoot(project);
        return Command.make(
            name,
            {
                suite: Flag.Literals('suite', ['all', ...suites]).pipe(Flag.withDefault('all'), Flag.withDescription('Suite to measure')),
                mode: Flag.Literals('mode', Struct.keys(modes)).pipe(Flag.withDefault('default'), Flag.withDescription('Compare with the baseline, record one, or measure without a verdict')),
                forceBaselineReset: Flag.Boolean('forceBaselineReset').pipe(Flag.withDefault(false), Flag.withDescription('Record a baseline looser than the committed one')),
            },
            Effect.fnUntraced(function* ({ suite, mode, forceBaselineReset }) {
                yield* Effect.forEach(
                    suite === 'all' ? suites : [suite],
                    Effect.fnUntraced(function* (selected) {
                        const gate = yield* BenchGate.open({
                            root: workspace,
                            ecosystem,
                            suite: selected,
                            artifact: join(workspace, '.artifacts/bench', ecosystem, `${selected}.json`),
                            ...NxWorkspace.benchmarkPaths({ root: NxWorkspace.relativize(workspace, project) }),
                            ...THRESHOLDS,
                            ...ROLES[modes[mode]],
                            forceBaselineReset,
                        });
                        const benchmarks = yield* measure({ workspace, suite: selected, mode });
                        yield* Schema.decodeEffect(Suite)({ ecosystem, suite: selected, benchmarks }).pipe(Effect.flatMap(gate.check));
                    }),
                    { discard: true },
                );
            }),
        ).pipe(Command.withDescription(description), Command.run({ version: '0.1.0' }));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchCli };
