import { assert, describe, it } from '@effect/vitest';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { Array, DateTime, Duration, Effect, Function, Layer, Number, Option, Schema, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const STARTED = DateTime.makeUnsafe('2026-01-01T00:00:10.000Z');
const row = (pid: number, parent: number, command = 'worker') => ({ pid, instance: `${pid}`, parentPid: parent, started: STARTED, commandLine: command });
const TREE = new ProcessTree({ processes: [row(1, 0), row(10, 1), row(20, 10), row(30, 20), row(40, 1)] });

// --- [TESTS] ---------------------------------------------------------------------------

describe(ProcessTree, () => {
    it('answers nothing for a PID outside the tree', () => {
        assert.deepStrictEqual([TREE.get(999), TREE.subtree(999), TREE.ancestor(999, Function.constTrue)], [Option.none(), Option.none(), Option.none()]);
    });

    it('finds the nearest ancestor that matches', () => {
        assert.deepStrictEqual(
            TREE.ancestor(30, ({ pid }) => pid < 20),
            Option.some(row(10, 1)),
        );
    });

    it.prop(
        'agrees with a walk up the last row of each PID, through cycles, orphans, and self-parents',
        { links: Schema.Array(Schema.Struct({ pid: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 8 })), parent: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 })) })).check(Schema.isMaxLength(12)) },
        ({ links }) => {
            const rows = links.map(({ pid, parent }, index) => row(pid, parent, `row ${index}`));
            const last = new Map(rows.map((entry) => [entry.pid, entry]));
            const tree = new ProcessTree({ processes: rows });
            const lineage = (start: number) =>
                Array.unfold({ pid: start, steps: last.size }, ({ pid, steps }) =>
                    Option.fromUndefinedOr(last.get(pid)).pipe(
                        Option.filter(() => steps > 0),
                        Option.map(({ parentPid }) => [pid, { pid: parentPid, steps: steps - 1 }] as const),
                    ),
                );
            const pids = Array.sort(last.keys(), Number.Order);
            assert.deepStrictEqual(
                pids.map((pid) => ({
                    entry: Option.getOrUndefined(tree.get(pid)),
                    members: Option.map(tree.subtree(pid), ({ processes }) =>
                        Array.sort(
                            processes.map((member) => member.pid),
                            Number.Order,
                        ),
                    ),
                    ancestors: pids.filter((other) => Option.isSome(tree.ancestor(pid, (member) => member.pid === other))),
                })),
                pids.map((pid) => ({ entry: last.get(pid), members: Option.some(pids.filter((other) => lineage(other).includes(pid))), ancestors: pids.filter((other) => other !== pid && lineage(pid).includes(other)) })),
            );
        },
    );

    it.effect(
        'asks the table for each process once',
        Effect.fnUntraced(
            function* () {
                const repeated = new ProcessTree({ processes: [row(10, 1, 'old'), row(10, 1, 'new'), row(20, 1)] });
                assert.deepStrictEqual([yield* repeated.cpuTime(), yield* new ProcessTree({ processes: [] }).cpuTime()], [Duration.millis(30), Duration.zero]);
            },
            Effect.provide(Layer.mock(ProcessTable, { cpuTime: (processes) => Effect.succeed(Duration.millis(Number.sumAll(processes.map(Struct.get('pid'))))) })),
        ),
    );
});
