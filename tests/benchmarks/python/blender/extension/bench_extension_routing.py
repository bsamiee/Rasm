"""Edit one layer's EXR delivery in a shot with separate render layers."""

import datetime
from pathlib import Path

import bpy
from expression import Ok, Some

from rasm.blender_host.plugin import Registered
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.compositing.render_layers.pass_files import FileSplit
from rasm.compositing.render_layers.routing import RoutingRow
from rasm.datablocks.rna.writes import written
from rasm.render_outputs.files.nodes import FileItems
from rasm.render_outputs.paths.templates import OutputPath, ScenePaths
from rasm.render_outputs.view_layers.passes import Derived, Family
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_view_layer_split_edited(benchmark: BenchmarkFixture, registered: Registered, scene: bpy.types.Scene, render_output_dir: Path) -> None:
    """Time pass routing when one delivery changes from layered to separate EXRs."""
    identity = registered((ScenePaths(), RoutingRow()))
    routing = settled(RoutingRow.bound(identity))
    settled(written(scene.render, ("engine",), "CYCLES"))
    subject = scene.view_layers[0]
    subject.name = "Hero"
    for name in ("Characters", "Set", "Atmosphere", "Holdouts", "Reflections"):
        scene.view_layers.new(name)
    for layer in scene.view_layers:
        chosen = routing.routing.struct(layer)
        chosen.split = FileSplit.CLASSES.name
        chosen.totals = {Family.DIFFUSE.name}
        chosen.derived = {Derived.DEPTH_MAP.name}

    outputs = routing.pathed.attached.struct(scene)
    outputs.template = "{layer}/{pass}/{frame:4}"
    folder = render_output_dir
    path = settled(OutputPath.of(outputs, scene, (str(folder), folder), Some(folder / "Shot.blend"), datetime.date(2026, 5, 1)))
    settled(routing.placed(scene, path))
    tree = routing.held(scene).value
    edited = routing.routing.struct(subject)

    def outputs_by_layer() -> dict[bpy.types.CompositorNodeOutputFile, tuple[str, tuple[str, ...]]]:
        return {
            node: (labels.layer, tuple(name for _, name in items))
            for node in tree.nodes
            if isinstance(node, bpy.types.CompositorNodeOutputFile)
            for labels, items in (settled(FileItems.read(node, identity.manifest.id)),)
            if labels is not None
        }

    def reconcile() -> bool:
        return settled(routing.reconciled(scene, bpy.context, Ok(path)))

    def split_delivery() -> None:
        edited.split = FileSplit.CLASSES.name
        reconcile()
        edited.split = FileSplit.PASSES.name

    unchanged = {node.as_pointer(): data for node, data in outputs_by_layer().items() if data[0] != subject.name}
    with no_datablock_leaks(label="view-layer split"):
        changed = benchmark.pedantic(reconcile, setup=split_delivery, rounds=30, warmup_rounds=2)
    assert changed
    scheduled = outputs_by_layer()
    assert {node.as_pointer(): data for node, data in scheduled.items() if data[0] != subject.name} == unchanged
    assert {node.layer for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeRLayers)} == set(scene.view_layers.keys())
    hero = tuple((node.format.file_format, names) for node, (layer, names) in scheduled.items() if layer == subject.name)
    assert hero
    assert {file_format for file_format, _ in hero} == {"OPEN_EXR"}
    assert {"Image", Family.DIFFUSE.total, Derived.DEPTH_MAP.label} <= {name for _, names in hero for name in names}
    assert any(
        link.is_valid and source.layer == subject.name and socket.name == "Image" and scheduled[target][0] == subject.name
        for link in tree.links
        for source, socket, target in ((link.from_node, link.from_socket, link.to_node),)
        if isinstance(source, bpy.types.CompositorNodeRLayers) and socket is not None and isinstance(target, bpy.types.CompositorNodeOutputFile) and target in scheduled
    )
    benchmark.extra_info["digest"] = digest_bytes(repr(sorted(scheduled.values())).encode())
