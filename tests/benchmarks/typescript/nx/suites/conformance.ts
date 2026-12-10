import { stripVTControlCharacters } from 'node:util';
import { Sample } from '@rasm/nx/benchmark/sample';
import { NxError } from '@rasm/nx/errors';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { GraphSession } from '@rasm/testing/nx/graph-session';
import { Hyperfine } from '@rasm/testing/nx/hyperfine';
import { Effect, Order, Record } from 'effect';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import { runProfile } from '#/runs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIN_RULE_COUNT = 5;

// --- [COMPOSITION] ---------------------------------------------------------------------

const conformanceSuite = {
    name: 'conformance',
    run: Effect.fnUntraced(function* ({ mode, profileDir, nxJson, graph }: Context) {
        const { batch } = runProfile(mode);
        const rules = nxJson.conformance?.rules ?? [];
        const expected = `No violations found across ${rules.length} ${rules.length === 1 ? 'rule' : 'rules'}.`;
        yield* Effect.filterOrFail(
            Effect.succeed(rules),
            (configured) => configured.length >= MIN_RULE_COUNT && configured.every(({ status }) => status !== 'disabled'),
            () => NxError.of({ _tag: 'Refused', detail: `conformance benchmark requires at least ${MIN_RULE_COUNT} enabled workspace rules` }, 'conformance'),
        );
        const session = yield* GraphSession.open('false');
        yield* session.showProjects().pipe(Effect.flatMap(({ stdout }) => GraphSession.verifyProjects(Record.keys(graph.nodes).toSorted(Order.String))(stdout)));
        const measured = yield* Hyperfine.run({
            args: ['conformance:check'],
            runs: batch,
            variables: session.variables,
            ...(profileDir !== undefined && { profileDir }),
            label: 'conformance:check',
            verify: (stdout) =>
                Effect.filterOrFail(
                    Effect.succeed(stripVTControlCharacters(stdout)),
                    (output) => output.includes('Conformance checks passed successfully') && output.includes(expected),
                    (output) => NxError.of({ _tag: 'Refused', detail: 'nx conformance:check did not confirm zero violations across all configured rules', findings: [output.trim().slice(-1000)] }, 'conformance'),
                ).pipe(Effect.map(() => benchmarkDigest([expected, ...rules.map(({ rule }) => rule).toSorted(Order.String)].join('\n')))),
        });
        const mean = Sample.of(measured.wallClockSamples).mean();
        const entry: BenchmarkEntry = {
            name: 'conformance:check',
            digest: measured.digest,
            metrics: Hyperfine.metrics(measured, {
                rule_count: { samples: [rules.length], polarity: 'higher', budget: 'ceiling' },
                violations: { samples: [0], budget: 'zero-tolerance' },
                js_wall_clock_ms: { samples: [measured.timingsMs.jsWallClockMs], unit: 'ms', budget: 'ceiling' },
                gc_total_ms: { samples: [measured.timingsMs.gcTotalMs], unit: 'ms', budget: 'ceiling' },
            }),
        };
        return { benchmarks: [entry], details: { timingsMs: measured.timingsMs, meanWallSeconds: mean, ruleCount: rules.length } };
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { conformanceSuite };
