"""Benchmarks for cold, no-op and incremental node group reconciliation."""

import bpy
from expression import Some
import pytest

from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import datablock_counts
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture
from rasm_extension.data import Identity
from rasm_extension.nodes import End, Graph, INPUTS, Interface, InterfaceKeys, InterfacePanel, Link, made, Node, NodeGroup, OwnedNodes, Socket
from rasm_records import content_hash

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_REGIMES = (pytest.param(25, 1, 8, 24, id="easy-25-nodes-1-level"), pytest.param(400, 6, 50, 1200, id="hard-400-nodes-6-levels"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _dag(key: str, nodes: int, depth: int, sockets: int, links: int, /, *, mutated: bool = False) -> NodeGroup:
    fan_in = 3 if depth > 1 else 1
    nested_links = links - fan_in * (nodes - 2 * depth - (depth - 1)) - depth

    def group(level_key: str, remaining: int, levels: int, entering_links: int, /) -> NodeGroup:
        node_count, extra = divmod(remaining, levels)
        count = node_count + (1 if extra else 0)
        connected_inputs = entering_links // (levels - 1) if levels > 1 else 0
        child = group(f"{level_key}_child", remaining - count, levels - 1, entering_links - connected_inputs) if levels > 1 else None
        math_count = count - 2 - int(child is not None)
        inputs = tuple(
            Socket(key=f"param_{index:03d}", name=f"Param {index:03d}", kind=bpy.types.NodeSocketFloat, default_value=float(index + int(mutated and levels == depth))) for index in range(sockets)
        )
        output = Socket(key="result", kind=bpy.types.NodeSocketFloat)
        panel_size = max(1, sockets // 4)
        panels = tuple(InterfacePanel(key=f"panel_{start}", inputs=inputs[start : start + panel_size]) for start in range(0, sockets, panel_size))
        math_names = tuple(f"math_{index:03d}" for index in range(math_count))
        graph_nodes = {
            INPUTS: Node(kind=bpy.types.NodeGroupInput),
            "output": Node(kind=bpy.types.NodeGroupOutput, members={"is_active_output": True}),
            **({"nested": Node(kind=bpy.types.GeometryNodeGroup, content=Some(child))} if child is not None else {}),
            **{name: Node(kind=bpy.types.ShaderNodeMath, members={"operation": "COMPARE" if mutated and index % 10 == 0 else "MULTIPLY_ADD"}) for index, name in enumerate(math_names)},
        }
        graph_links = (
            *(Link(source=End(node=INPUTS, socket=socket.key), target=End(node="nested", socket=socket.key)) for socket in inputs[:connected_inputs]),
            *(
                Link(source=source, target=End(node=name, socket=target))
                for index, name in enumerate(math_names)
                for source, target in (
                    (End(node=math_names[index - 1], socket=0) if index else End(node="nested", socket=output.key) if child is not None else End(node=INPUTS, socket=inputs[0].key), 0),
                    (End(node=math_names[index - 3], socket=0) if index >= 3 else End(node=INPUTS, socket=inputs[index % sockets].key), 1),
                    (End(node=INPUTS, socket=inputs[(index + 1) % sockets].key), 2),
                )[:fan_in]
            ),
            Link(source=End(node=math_names[-1], socket=0), target=End(node="output", socket=output.key)),
        )
        return NodeGroup(
            key=level_key, name=f"Bench {level_key}", interface=Interface(outputs=(output,), panels=panels), graph=Graph(kind=bpy.types.GeometryNodeTree, nodes=graph_nodes, links=graph_links)
        )

    return group(key, nodes, depth, nested_links)


def _verified(group: NodeGroup, tree: bpy.types.NodeTree, identity: Identity, /) -> tuple[str, ...]:
    assert len(tree.nodes) == len(group.graph.nodes)
    assert len(tree.links) == len(group.graph.links)
    keyed = OwnedNodes.of(tree, identity, group.graph.contents)
    live = keyed.nodes
    assert live.keys() == group.graph.nodes.keys()
    assert all(isinstance(live[name], desired[0].kind) for name, desired in group.graph.placed.items())
    operations = {name: node.operation for name, node in live.items() if isinstance(node, bpy.types.ShaderNodeMath)}
    assert operations == {name: node.paths["operation",] for name, (node, _) in group.graph.placed.items() if node.kind is bpy.types.ShaderNodeMath}
    actual_links = frozenset((link.from_socket, link.to_socket) for link in tree.links)
    expected_links = frozenset(
        (settled(keyed.socket(link.source.node, link.source.socket, output=True)), settled(keyed.socket(link.target.node, link.target.socket, output=False))) for link in group.graph.links
    )
    assert actual_links == expected_links
    keys = InterfaceKeys.of(tree, identity)
    defaults = {socket.key: settled(keys.item(socket.key, bpy.types.NodeTreeInterfaceSocketFloat)).default_value for panel in group.interface.panels for socket in panel.inputs}
    assert defaults == {socket.key: socket.default_value for panel in group.interface.panels for socket in panel.inputs}
    digest = content_hash(NodeGroup, digest_node_tree(tree), operations, defaults).hex()

    def nested(name: str, desired: NodeGroup) -> tuple[str, ...]:
        actual = live[name]
        assert isinstance(actual, bpy.types.GeometryNodeGroup)
        assert actual.node_tree is not None
        return _verified(desired, actual.node_tree, identity)

    return (digest, *(child_digest for name, child in group.graph.contents.items() if isinstance(child, NodeGroup) for child_digest in nested(name, child)))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("node_count,depth,socket_count,link_count", _REGIMES)
def test_bench_nodes_cold_build(benchmark: BenchmarkFixture, identity: Identity, node_count: int, depth: int, socket_count: int, link_count: int) -> None:
    """Measures reconciliation into fresh nested node groups without timing fixture removal."""
    group = _dag(f"dag_{node_count}", node_count, depth, socket_count, link_count)
    original = frozenset(tree.session_uid for tree in bpy.data.node_groups)
    before_ids = datablock_counts()

    def setup() -> None:
        created = tuple(tree for tree in bpy.data.node_groups if tree.session_uid not in original)
        if created:
            assert len(created) == depth
            assert datablock_counts() == {**before_ids, "GeometryNodeTree": before_ids.get("GeometryNodeTree", 0) + depth}
        bpy.data.batch_remove(ids=created)
        assert datablock_counts() == before_ids

    tree = benchmark.pedantic(lambda: settled(made(group, identity)), setup=setup, rounds=5, warmup_rounds=1, iterations=1)
    assert len(bpy.data.node_groups) == len(original) + depth
    verified = _verified(group, tree, identity)
    benchmark.extra_info.update(digest=verified[0], digests=verified)


@pytest.mark.parametrize("node_count,depth,socket_count,link_count", _REGIMES)
def test_bench_nodes_noop_reconcile(benchmark: BenchmarkFixture, identity: Identity, node_count: int, depth: int, socket_count: int, link_count: int) -> None:
    """Measures idempotent reconciliation with no additional node tree allocations."""
    group = _dag(f"dag_{node_count}", node_count, depth, socket_count, link_count)
    tree = settled(made(group, identity))
    expected = _verified(group, tree, identity)
    before_ids = datablock_counts()

    reconciled = benchmark(lambda: settled(made(group, identity)))
    assert reconciled == tree
    assert _verified(group, reconciled, identity) == expected
    assert datablock_counts() == before_ids
    benchmark.extra_info.update(digest=expected[0], digests=expected)


@pytest.mark.parametrize("node_count,depth,socket_count,link_count", _REGIMES)
def test_bench_nodes_incremental_diff_reconcile(benchmark: BenchmarkFixture, identity: Identity, node_count: int, depth: int, socket_count: int, link_count: int) -> None:
    """Measures a ten-percent node diff and changed socket defaults against a restored base each round."""
    key = f"inc_{node_count}"
    base = _dag(key, node_count, depth, socket_count, link_count)
    mutated = _dag(key, node_count, depth, socket_count, link_count, mutated=True)
    tree = settled(made(base, identity))
    expected = _verified(base, tree, identity)
    before_ids = datablock_counts()

    def setup() -> None:
        restored = settled(made(base, identity))
        assert restored == tree
        assert _verified(base, restored, identity) == expected
        assert datablock_counts() == before_ids

    reconciled = benchmark.pedantic(lambda: settled(made(mutated, identity)), setup=setup, rounds=5, warmup_rounds=1, iterations=1)
    assert reconciled == tree
    verified = _verified(mutated, reconciled, identity)
    assert verified != expected
    benchmark.extra_info.update(digest=verified[0], digests=verified)
    assert datablock_counts() == before_ids
