import { join, posix, relative, sep } from 'node:path';
import { arch, platform, versions } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import type { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { searchForWorkspaceRoot } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROLES = {
    gated: { diagnostic: false, updateBaseline: false },
    update: { diagnostic: false, updateBaseline: true },
    diagnostic: { diagnostic: true, updateBaseline: false },
} as const;
const DEFAULT_INSTALL = ['pnpm', 'install', '--frozen-lockfile', '--offline'] as const;
const DEFAULT_THRESHOLDS = { alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.05 } as const;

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
        install = DEFAULT_INSTALL,
        thresholds,
        host,
    }: {
        readonly name: string;
        readonly description: string;
        readonly ecosystem: string;
        readonly project: string;
        readonly suites: readonly Name[];
        readonly modes: Readonly<Record<Mode | 'default', keyof typeof ROLES>>;
        readonly measure: (context: { readonly workspace: string; readonly suite: Name; readonly mode: Mode | 'default'; readonly paired: boolean }) => Effect.Effect<(typeof Suite.Encoded)['benchmarks'], E, R>;
        readonly install?: readonly [string, ...string[]] | null;
        readonly thresholds?: ConstructorParameters<typeof Policy>[0];
        readonly host?: Partial<NonNullable<Suite['host']>>;
    }) => {
        const workspace = searchForWorkspaceRoot(project);
        const start = relative(workspace, project).split(sep).join('/') || '.';
        const hub = Array.findFirst([start, ...Array.unfold(start, (at) => Option.liftPredicate(posix.dirname(at), (parent) => parent !== at).pipe(Option.map((parent) => [parent, parent] as const)))], (at) => posix.basename(at) === 'benchmarks');
        return Command.make(
            name,
            {
                suite: Flag.Literals('suite', ['all', ...suites]).pipe(Flag.withDefault('all'), Flag.withDescription('Suite to measure')),
                mode: Flag.Literals('mode', Struct.keys(modes)).pipe(Flag.withDefault('default'), Flag.withDescription('Compare with the baseline, record one, or measure without a verdict')),
                baseRef: Flag.String('base-ref').pipe(Flag.withSchema(Schema.NonEmptyString), Flag.optional, Flag.withDescription('Git ref whose merge base with HEAD is paired in alternating ABBA rounds')),
                forceBaselineReset: Flag.Boolean('forceBaselineReset').pipe(Flag.withDefault(false), Flag.withDescription('Record a baseline looser than the committed one')),
                rounds: Flag.Int('rounds').pipe(Flag.withSchema(Schema.Int.check(Schema.isGreaterThan(0))), Flag.optional, Flag.withDescription('Minimum measurement rounds in stored baseline mode')),
                pairs: Flag.Int('pairs').pipe(Flag.withSchema(Schema.Int.check(Schema.isGreaterThanOrEqualTo(6))), Flag.optional, Flag.withDescription('Minimum ABBA round pairs in --base-ref mode')),
            },
            Effect.fnUntraced(function* ({ suite, mode, baseRef, forceBaselineReset, rounds, pairs }) {
                const role = ROLES[modes[mode]];
                const paired = Option.isSome(baseRef);
                yield* paired && (role.diagnostic || role.updateBaseline) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'paired --base-ref runs require a non-diagnostic mode without baseline updates' }, name)) : Effect.void;
                const selectedSuites = suite === 'all' ? suites : [suite];
                const baselinesDir = hub.pipe(
                    Option.map((at) => posix.join(at, 'baselines')),
                    Option.getOrUndefined,
                );
                const ledgerPath = hub.pipe(
                    Option.map((at) => posix.join(at, 'ledger/decision.tsv')),
                    Option.getOrUndefined,
                );
                const staged = yield* Option.match(baseRef, {
                    onNone: () => Effect.succeedNone,
                    onSome: (ref) => BenchGate.base({ root: workspace, ref, ...(install !== null && { install }) }).pipe(Effect.asSome),
                });
                const round = (rootDir: string, selected: Name) =>
                    Effect.flatMap(measure({ workspace: rootDir, suite: selected, mode, paired }), (benchmarks) =>
                        Schema.decodeEffect(Suite)({
                            ecosystem,
                            suite: selected,
                            host: { platform, arch, nodeVersion: versions.node, v8Version: versions.v8, ...host },
                            benchmarks,
                        }),
                    );
                yield* Effect.forEach(
                    selectedSuites,
                    Effect.fnUntraced(function* (selected) {
                        const gate = yield* BenchGate.open({
                            root: workspace,
                            ecosystem,
                            suite: selected,
                            artifact: join(workspace, '.artifacts/bench', ecosystem, `${selected}.json`),
                            ...(baselinesDir !== undefined && { baselinesDir }),
                            ...(ledgerPath !== undefined && { ledgerPath }),
                            ...DEFAULT_THRESHOLDS,
                            ...thresholds,
                            diagnostic: role.diagnostic || paired,
                            updateBaseline: !paired && role.updateBaseline,
                            forceBaselineReset,
                        });
                        yield* Option.match(staged, {
                            onNone: () => gate.measure(() => round(workspace, selected), Option.getOrUndefined(rounds)),
                            onSome: ({ sha, tree }) => gate.paired({ base: () => round(tree, selected), head: () => round(workspace, selected), baseCommit: sha, minimum: Option.getOrUndefined(pairs) }),
                        });
                    }),
                    { discard: true },
                );
            }),
        ).pipe(Command.withDescription(description), Command.run({ version: '0.1.0' }));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchCli };
