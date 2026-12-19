"""Node group construction and reconciliation of `rasm.blender.nodes`: a cold nested build, a pass finding nothing to change beside unowned groups, and a ten-percent change."""

from functools import partial

import bpy
from expression import Some
from expression.collections import seq
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.nodes.graph import End, Graph, INPUTS, Link, Node
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.reconcile import made, NodeGroup
from rasm.blender.nodes.trees import group_tree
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
    """Nests `depth` geometry node groups holding `nodes` nodes in all, each level a multiply-add chain over its paneled inputs and its child's result.

    Returns:
        A node group with comparisons every tenth node and raised input defaults when mutated.
    """

    def level(at: int, remaining: int) -> NodeGroup:
        count = -(-remaining // (depth - at))
        child = Some(level(at + 1, remaining - count)) if at + 1 < depth else None
        inputs = tuple(Socket(key=f"param_{index:03d}", name=f"Param {index:03d}", kind=bpy.types.NodeSocketFloat, default_value=float(index + int(mutated and at == 0))) for index in range(sockets))
        output = Socket(key="result", kind=bpy.types.NodeSocketFloat)
        panel = max(1, sockets // 4)
        maths = tuple(f"math_{index:03d}" for index in range(count - 2 - int(child is not None)))
        head = End(node="nested", socket=output.key) if child is not None else End(node=INPUTS, socket=inputs[0].key)
        return NodeGroup(
            key=f"{key}_{at}",
            name=f"Bench {key} {at}",
            interface=Interface(outputs=(output,), panels=tuple(InterfacePanel(key=f"panel_{start}", inputs=inputs[start : start + panel]) for start in range(0, sockets, panel))),
            graph=Graph(
                kind=bpy.types.GeometryNodeTree,
                nodes={
                    INPUTS: Node(kind=bpy.types.NodeGroupInput),
                    "output": Node(kind=bpy.types.NodeGroupOutput, members={"is_active_output": True}),
                    **({"nested": Node(kind=bpy.types.GeometryNodeGroup, content=child)} if child is not None else {}),
                    **{name: Node(kind=bpy.types.ShaderNodeMath, members={"operation": "COMPARE" if mutated and index % 10 == 0 else "MULTIPLY_ADD"}) for index, name in enumerate(maths)},
                },
                links=(
                    *(Link(source=End(node=INPUTS, socket=socket.key), target=End(node="nested", socket=socket.key)) for socket in (inputs if child is not None else ())),
                    *(
                        Link(source=source, target=End(node=name, socket=slot))
                        for index, name in enumerate(maths)
                        for slot, source in enumerate((
                            End(node=maths[index - 1], socket=0) if index else head,
                            End(node=maths[index - 3], socket=0) if index >= 3 else End(node=INPUTS, socket=inputs[index % sockets].key),
                            End(node=INPUTS, socket=inputs[(index + 1) % sockets].key),
                        ))
                    ),
                    Link(source=End(node=maths[-1], socket=0), target=End(node="output", socket=output.key)),
                ),
            ),
        )

    return level(0, nodes)


def _fingerprint(tree: bpy.types.NodeTree, /) -> str:
    operations = {node.name: node.operation for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeMath)}
    defaults = {item.identifier: item.default_value for item in tree.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocketFloat)}
    nested = tuple(_fingerprint(child) for node in sorted(tree.nodes, key=lambda node: node.name) for child in group_tree(node).to_list())
    return content_hash(NodeGroup, digest_node_tree(tree), operations, defaults, nested).hex()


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

    def bystander(index: int, /) -> None:
        bpy.data.node_groups.new(f"Bystander {index:03d}", "GeometryNodeTree")

    seq.iter(bystander)(range(groups))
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
