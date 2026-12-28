import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { ProcessTree } from '@rasm/process/tree';
import { DateTime, Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const row = (pid: number, parentPid: number, instance = String(pid)) => ({ pid, instance, parentPid, started: DateTime.makeUnsafe(0), commandLine: 'worker' });

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps the latest instance per PID and limits traversal to parents and children in that snapshot', () => {
    const former = new ProcessTree({ processes: [row(40, 30), row(10, 99), row(20, 10, 'former'), row(30, 20), row(0, 0)] });
    const current = row(20, 30, 'current');
    const tree = new ProcessTree({ processes: [...former.processes, current] });

    assert.deepStrictEqual(tree.processes, [row(0, 0), row(10, 99), current, row(30, 20), row(40, 30)]);
    assertSome(tree.ancestor(40), row(30, 20));
    assertSome(
        tree.ancestor(40, ({ pid }) => pid < 30),
        current,
    );
    assertNone(tree.ancestor(40, ({ pid }) => pid < 30, { radius: 1 }));
    assertNone(tree.ancestor(20, ({ pid }) => pid === 20));
    assertNone(tree.ancestor(10));
    assertNone(tree.ancestor(0));
    assertNone(tree.subtree(20, { instance: 'former' }));
    assertNone(tree.subtree(99));
    assertNone(tree.ancestor(99));
    assert.deepStrictEqual(Option.getOrThrow(tree.subtree(10)).processes, [row(10, 99)]);
    assert.deepStrictEqual(Option.getOrThrow(tree.subtree(20, { radius: 1 })).processes, [current, row(30, 20)]);
    assert.deepStrictEqual(Option.getOrThrow(tree.subtree(20, { instance: 'current' })).processes, [current, row(30, 20), row(40, 30)]);
    assertSome(
        former.ancestor(40, ({ pid }) => pid === 10),
        row(10, 99),
    );
});
