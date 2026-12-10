"""Benchmarks for `rasm_extension.nodes` reconciliation: cold build, idempotent no-op, and 10% incremental DAG diffs."""

import bpy
import pytest
from rasm_bench_blender_support import assert_zero_datablock_leak, BenchmarkFixture, digest_node_tree, snapshot_datablocks

from rasm_extension.data import Identity
from rasm_extension.nodes import End, Graph, INPUTS, Interface, InterfacePanel, Link, made, Node, NodeGroup, Socket
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _build_dag_group(key: str, *, node_count: int, socket_count: int, mutate_fraction: float = 0.0) -> NodeGroup:
    inputs = tuple(
        Socket(
            key=f"param_{index:03d}",
            name=f"Param {index:03d}",
            kind=bpy.types.NodeSocketFloat,
            default_value=float(index) * (1.25 if mutate_fraction > 0.0 and index % max(1, round(1.0 / mutate_fraction)) == 0 else 1.0),
        )
        for index in range(socket_count)
    )
    panel_size = max(1, socket_count // 4)
    panels = tuple(InterfacePanel(key=f"panel_{group_idx}", inputs=inputs[group_idx * panel_size : (group_idx + 1) * panel_size]) for group_idx in range(len(inputs) // panel_size))
    trailing_inputs = inputs[len(panels) * panel_size :]
    result_socket = Socket(key="result", name="Result", kind=bpy.types.NodeSocketFloat)

    nodes: dict[str, Node] = {INPUTS: Node(kind=bpy.types.NodeGroupInput), "output": Node(kind=bpy.types.NodeGroupOutput, members={"is_active_output": True})}
    links: list[Link] = []
    stride = max(1, round(1.0 / mutate_fraction)) if mutate_fraction > 0.0 else 0
    for index in range(node_count):
        name = f"math_{index:03d}"
        operation = "MULTIPLY" if (stride > 0 and index % stride == 0) else ("ADD" if index % 2 == 0 else "MAXIMUM")
        nodes[name] = Node(kind=bpy.types.ShaderNodeMath, members={"operation": operation})
        if index == 0:
            links.append(Link(source=End(node=INPUTS, socket=inputs[0].key), target=End(node=name, socket="Value")))
            links.append(Link(source=End(node=INPUTS, socket=inputs[1 % socket_count].key), target=End(node=name, socket="Value_001")))
        else:
            prev = f"math_{index - 1:03d}"
            fan = f"math_{max(0, index - 3):03d}" if index >= 3 and index % 4 == 0 else INPUTS
            fan_socket = "Value" if fan != INPUTS else inputs[index % socket_count].key
            links.append(Link(source=End(node=prev, socket="Value"), target=End(node=name, socket="Value")))
            links.append(Link(source=End(node=fan, socket=fan_socket), target=End(node=name, socket="Value_001")))
    links.append(Link(source=End(node=f"math_{node_count - 1:03d}", socket="Value"), target=End(node="output", socket="result")))

    return NodeGroup(
        key=key,
        name=f"Bench {key}",
        interface=Interface(inputs=trailing_inputs, outputs=(result_socket,), panels=panels),
        graph=Graph(kind=bpy.types.GeometryNodeTree, nodes=nodes, links=tuple(links)),
    )


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("node_count,socket_count", [pytest.param(25, 8, id="easy-25-nodes"), pytest.param(240, 40, id="hard-240-nodes")])
def test_bench_nodes_cold_build_and_noop_reconcile(benchmark: BenchmarkFixture, identity: Identity, node_count: int, socket_count: int) -> None:
    """Measures idempotent no-op reconciliation after initial DAG build and asserts zero leaked datablocks."""
    group = _build_dag_group(f"dag_{node_count}", node_count=node_count, socket_count=socket_count)
    tree = settled(made(group, identity))
    expected_digest = digest_node_tree(tree)
    before_ids = snapshot_datablocks()

    reconciled = benchmark(lambda: settled(made(group, identity)))
    assert reconciled == tree
    assert digest_node_tree(reconciled) == expected_digest
    assert_zero_datablock_leak(before_ids, snapshot_datablocks(), label=f"nodes-noop-{node_count}")


@pytest.mark.parametrize("node_count,socket_count", [pytest.param(25, 8, id="easy-25-nodes-10pct-diff"), pytest.param(240, 40, id="hard-240-nodes-10pct-diff")])
def test_bench_nodes_incremental_diff_reconcile(benchmark: BenchmarkFixture, identity: Identity, node_count: int, socket_count: int) -> None:
    """Measures alternating 10% incremental node-operation and interface-default diffs on an existing DAG."""
    base = _build_dag_group(f"inc_{node_count}", node_count=node_count, socket_count=socket_count, mutate_fraction=0.0)
    mutated = _build_dag_group(f"inc_{node_count}", node_count=node_count, socket_count=socket_count, mutate_fraction=0.10)
    tree = settled(made(base, identity))
    before_ids = snapshot_datablocks()

    def run() -> tuple[str, str]:
        first = settled(made(mutated, identity))
        second = settled(made(base, identity))
        return digest_node_tree(first), digest_node_tree(second)

    mutated_digest, restored_digest = benchmark(run)
    assert mutated_digest != restored_digest
    assert restored_digest == digest_node_tree(tree)
    assert_zero_datablock_leak(before_ids, snapshot_datablocks(), label=f"nodes-inc-{node_count}")
