import { availableParallelism } from 'node:os';
import { arch, platform } from 'node:process';
import type { Policy } from '@rasm/nx/benchmark/policy';
import { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Number, Option, Record, Struct } from 'effect';
import type { Report } from '#/executors/bench/report';

// --- [OPERATIONS] ----------------------------------------------------------------------

const byStack = (sites: ReturnType<Report['sites']>): Record.ReadonlyRecord<string, { readonly allocations: number; readonly bytes: number }> =>
    Option.match(sites, {
        onNone: () => ({}),
        onSome: (held) =>
            Record.map(
                Array.groupBy(held, ({ stack }) => Array.match(stack, { onEmpty: () => 'callers past the site table', onNonEmpty: Array.join(' < ') })),
                (same) => ({ allocations: Number.sumAll(same.map(Struct.get('allocations'))), bytes: Number.sumAll(same.map(Struct.get('bytes'))) }),
            ),
    });

const formatted = (value: number) => globalThis.Number(value.toPrecision(6)).toString();

// --- [COMPOSITION] ---------------------------------------------------------------------

const Comparison = {
    align: (pairs: Array.NonEmptyReadonlyArray<{ readonly base: Report; readonly head: Report }>, commit: string) => {
        const rounds = Array.map(pairs, ({ base, head }) => ({ base: base.valid, head: head.valid }));
        const [first] = rounds;
        const [{ head }] = pairs;
        const names = Array.intersection(Record.keys(first.head), Record.keys(first.base));
        const cases = names.map((name) => ({
            name,
            digests: Option.all({ base: Option.fromUndefinedOr(first.base[name]?.digest), head: Option.fromUndefinedOr(first.head[name]?.digest) }),
            columns: Array.dedupe(rounds.flatMap((round) => Record.keys(round.head[name]?.metrics ?? {}))).flatMap((metric) =>
                Array.match(
                    rounds.flatMap((round) => {
                        const base = round.base[name]?.metrics[metric];
                        const series = round.head[name]?.metrics[metric];
                        return base === undefined || series === undefined ? [] : [{ series, base: base.samples, head: series.samples }];
                    }),
                    { onEmpty: () => [], onNonEmpty: (both) => [{ metric, both }] },
                ),
            ),
        }));
        const side = (at: 'base' | 'head', identity: { readonly commit?: string }) =>
            new Suite({
                ...head.suite,
                host: { platform, arch, cpuCores: availableParallelism(), ...head.suite.host, ...identity },
                benchmarks: cases.map(({ name, digests, columns }) => ({
                    name,
                    ...Option.match(digests, { onNone: () => ({}), onSome: (stated) => ({ digest: stated[at] }) }),
                    metrics: Record.fromEntries(
                        columns.map(({ metric, both }) => {
                            const held = Array.map(both, Struct.get(at));
                            return [metric, { ...Struct.omit(both[0].series, ['rounds']), samples: Array.flatten(held), rounds: held }] as const;
                        }),
                    ),
                })),
            });
        return { base: side('base', { commit }), head: side('head', {}), added: Array.difference(Record.keys(first.head), names) };
    },
    moved: (policy: Policy, { base, head }: { readonly base: Suite; readonly head: Suite }, mode: 'stored' | 'paired') => {
        const times = Number.max(1, policy.required(head, mode));
        const repeated = (suite: Suite) =>
            new Suite({
                ...suite,
                benchmarks: suite.benchmarks.map((entry) => ({
                    ...entry,
                    metrics: Record.map(entry.metrics, (series) => {
                        const rounds = Array.flatten(Array.replicate(series.rounds ?? Array.of(series.samples), times));
                        return { ...series, samples: Array.flatten(rounds), rounds };
                    }),
                })),
            });
        const { comparisons } = policy.evaluateSuite(repeated(base), repeated(head), mode);
        return { compared: comparisons.length, names: Array.union(Array.dedupe(comparisons.filter(({ status }) => status !== 'unchanged').map(Struct.get('benchmark'))), Comparison.unmeasured(head, mode)) };
    },
    unmeasured: (suite: Suite, mode: 'stored' | 'paired') => Array.difference(suite.benchmarks.map(Struct.get('name')), suite.forGate(mode).benchmarks.map(Struct.get('name'))),
    only: (suite: Suite, names: readonly string[]) =>
        new Suite({
            ...suite,
            benchmarks: suite.benchmarks.flatMap((entry) => (names.includes(entry.name) ? [{ ...entry, metrics: Record.map(entry.metrics, ({ samples: [sample], ...series }) => ({ ...series, samples: Array.of(sample), rounds: Array.of(Array.of(sample)) })) }] : [])),
        }),
    causes: (base: ReturnType<Report['sites']>, head: ReturnType<Report['sites']>) => {
        const was = byStack(base);
        const is = byStack(head);
        const none = { allocations: 0, bytes: 0 };
        const from = (value: number) => (Option.isNone(base) ? '' : `${formatted(value)} -> `);
        return Array.union(Record.keys(is), Record.keys(was))
            .map((stack) => ({ stack, old: was[stack] ?? none, next: is[stack] ?? none }))
            .filter(({ old, next }) => old.allocations !== next.allocations || old.bytes !== next.bytes)
            .toSorted((left, right) => right.next.bytes - right.old.bytes - (left.next.bytes - left.old.bytes))
            .map(({ stack, old, next }) => `${from(old.allocations)}${formatted(next.allocations)} allocations, ${from(old.bytes)}${formatted(next.bytes)} bytes per iteration in ${stack}`);
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Comparison };
