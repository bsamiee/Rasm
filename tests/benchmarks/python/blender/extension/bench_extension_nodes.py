"""Node group construction and reconciliation of `rasm.blender.nodes`: a cold nested build, a pass finding nothing to change beside unowned groups, and a ten-percent change."""

from functools import partial, reduce
from itertools import cycle

import bpy
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.nodes.graph import End, RESULT
from rasm.blender.nodes.groups import built, placed
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.reconcile import made, NodeGroup
from rasm.blender.nodes.terms import Expr, group_input, math
from rasm.blender.nodes.trees import nested
from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.telemetry import datablock_counts
from rasm.records.stores import content_hash
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.parametrize("nodes,depth,sockets", [pytest.param(25, 1, 8, id="nodes=25-depth=1-sockets=8"), pytest.param(400, 6, 50, id="nodes=400-depth=6-sockets=50")])

_ROUNDS = 30

# --- [OPERATIONS] -----------------------------------------------------------------------


def _nested(key: str, nodes: int, depth: int, sockets: int, /, *, mutated: bool = False) -> NodeGroup:
    """Builds each nested group through the same expression compiler as authored node groups."""
    quotient, remainder = divmod(nodes, depth)
    output = Socket(key=RESULT, kind=bpy.types.NodeSocketFloat)
    panel = max(1, sockets // 4)

    def level(child: NodeGroup | None, at: int) -> NodeGroup:
        offset = int(mutated and at == 0)
        inputs = tuple(Socket(key=f"param_{i:03d}", name=f"Param {i:03d}", kind=bpy.types.NodeSocketFloat, default_value=float(i + offset)) for i in range(sockets))
        values = tuple(group_input(socket.key) for socket in inputs)
        head = values[0] if child is None else placed(child, {socket.key: value for socket, value in zip(inputs, values, strict=True)}, output.key).keyed("nested")
        panels = tuple(InterfacePanel(key=f"panel_{start}", inputs=inputs[start : start + panel]) for start in range(0, sockets, panel))
        count = quotient + (at < remainder) - 2 - (child is not None)

        def step(previous: Expr, row: tuple[int, Expr]) -> Expr:
            index, bias = row
            factor = values[index] if index < 3 else End(node=f"math_{index - 3:03d}")
            operation = "COMPARE" if mutated and index % 10 == 0 else "MULTIPLY_ADD"
            return math(operation, previous, factor, bias).keyed(f"math_{index:03d}")

        result = reduce(step, zip(range(count), cycle((*values[1:], values[0])), strict=False), head)
        return settled(built(f"{key}_{at}", Interface(outputs=(output,), panels=panels), {output.key: result}, bpy.types.GeometryNodeTree))

    inner = level(None, depth - 1)
    return reduce(level, reversed(range(depth - 1)), inner)


def _fingerprint(tree: bpy.types.NodeTree, /) -> str:
    return content_hash(
        NodeGroup,
        tuple(
            (
                digest_node_tree(group),
                {node.name: node.operation for node in group.nodes if isinstance(node, bpy.types.ShaderNodeMath)},
                {item.identifier: item.default_value for item in group.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocketFloat)},
            )
            for group in nested((tree,))
        ),
    ).hex()


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_made(benchmark: BenchmarkFixture, identity: Identity, nodes: int, depth: int, sockets: int) -> None:
    """Measures the build of fresh nested node groups, the groups of the previous round removed in setup."""
    group = _nested("made", nodes, depth, sockets)
    original = frozenset(tree.session_uid for tree in bpy.data.node_groups)
    before = datablock_counts()

    tree = benchmark.pedantic(
        lambda: settled(made(group, identity)),
        setup=lambda: bpy.data.batch_remove(ids=tuple(tree for tree in bpy.data.node_groups if tree.session_uid not in original)),
        rounds=_ROUNDS,
        warmup_rounds=1,
    )
    assert datablock_counts() == {**before, "GeometryNodeTree": before.get("GeometryNodeTree", 0) + depth}
    benchmark.extra_info["digest"] = _fingerprint(tree)


@pytest.mark.parametrize("groups", [pytest.param(0, id="groups=0"), pytest.param(500, id="groups=500")])
def test_reconciled_unchanged(benchmark: BenchmarkFixture, identity: Identity, nodes: int, depth: int, sockets: int, groups: int) -> None:
    """Measures a reconciliation finding nothing to change in a file holding `groups` unowned node groups, each read for its ownership mark."""
    for index in range(groups):
        bpy.data.node_groups.new(f"Bystander {index:03d}", "GeometryNodeTree")
    group = _nested("unchanged", nodes, depth, sockets)
    tree = settled(made(group, identity))
    expected = _fingerprint(tree)
    before = datablock_counts()
    reconcile = partial(made, group, identity)

    assert settled(benchmark(reconcile)) == tree
    assert _fingerprint(tree) == expected
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": expected, **counted(reconcile, calls=16)}


def test_reconciled(benchmark: BenchmarkFixture, identity: Identity, nodes: int, depth: int, sockets: int) -> None:
    """Measures a ten-percent operation change and new top-level defaults, the base group restored in setup."""
    base, mutated = _nested("changed", nodes, depth, sockets), _nested("changed", nodes, depth, sockets, mutated=True)
    tree = settled(made(base, identity))
    expected = _fingerprint(tree)
    before = datablock_counts()

    def restored() -> None:
        settled(made(base, identity))

    assert benchmark.pedantic(lambda: settled(made(mutated, identity)), setup=restored, rounds=_ROUNDS, warmup_rounds=1) == tree
    digest = _fingerprint(tree)
    assert digest != expected
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest
