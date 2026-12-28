import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { ProcessTree } from '@rasm/process/tree';
import { DateTime, Option, Order, Schema, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const row = (pid: number, parentPid: number, instance = String(pid)) => ({ pid, instance, parentPid, started: DateTime.makeUnsafe(0), commandLine: 'worker' });

// --- [TESTS] ---------------------------------------------------------------------------

describe(ProcessTree, () => {
    it('walks the latest parent links through a cycle and ignores missing parents', () => {
        const current = row(20, 30, 'current');
        const tree = new ProcessTree({ processes: [row(10, 99), row(20, 10, 'former'), row(30, 20), row(40, 30), row(50, 50), current] });

        assertSome(tree.get(20), current);
        assertSome(tree.ancestor(40), row(30, 20));
        assertSome(
            tree.ancestor(40, ({ pid }) => pid < 30),
            current,
        );
        assertNone(tree.ancestor(40, ({ pid }) => pid < 30, { radius: 1 }));
        assertNone(tree.ancestor(20, ({ pid }) => pid === 20));
        assertNone(tree.ancestor(10));
        assertNone(tree.ancestor(50));
        assertNone(tree.get(99));
        assertNone(tree.subtree(99));
        assertNone(tree.ancestor(99));
        assert.sameMembers(Option.getOrThrow(tree.subtree(20)).processes.map(Struct.get('pid')), [20, 30, 40]);
        assert.sameMembers(Option.getOrThrow(tree.subtree(20, { radius: 1 })).processes.map(Struct.get('pid')), [20, 30]);
    });

    it.prop('includes exactly the processes whose parent chain contains the root', { links: Schema.NonEmptyArray(Schema.Tuple([Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 8 })), Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 }))])).check(Schema.isMaxLength(14)) }, ({ links }) => {
        const parents = new Map(links);
        const tree = new ProcessTree({ processes: links.map(([pid, parent]) => row(pid, parent)) });
        const descendsFrom = (pid: number, root: number, remaining: number): boolean => {
            const parent = parents.get(pid);
            return pid === root || (remaining > 0 && parent !== undefined && descendsFrom(parent, root, remaining - 1));
        };
        const pids = [...parents.keys()];

        assert.sameDeepMembers(
            [...tree.processes],
            [...parents].map(([pid, parent]) => row(pid, parent)),
        );
        assert.deepStrictEqual(
            pids.map((pid) => Option.getOrThrow(tree.subtree(pid)).processes.map(Struct.get('pid')).toSorted(Order.Number)),
            pids.map((root) => pids.filter((pid) => descendsFrom(pid, root, parents.size)).toSorted(Order.Number)),
        );
    });
});
