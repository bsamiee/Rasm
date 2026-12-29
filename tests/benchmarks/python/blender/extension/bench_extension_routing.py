"""Edit one layer's EXR delivery in a shot with separate render layers."""

from pathlib import Path

import bpy
from expression import Ok

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import no_datablock_leaks
from rasm.datablocks.rna.writes import write
from rasm.render.files.controls import FileOutputs
from rasm.render.files.nodes import FileItems
from rasm.render.files.passes import FileSplit
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.view_layers.passes import Derived, Family
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_view_layer_split_edited(benchmark: BenchmarkFixture, registered: Registered, scene: bpy.types.Scene, render_output_directory: Path) -> None:
    """Time pass routing when one delivery changes from layered to separate EXRs."""
    addon = registered((ScenePaths(), FileOutputs()))
    routing = settled(FileOutputs.settings.bound(addon))
    settled(write(scene.render, {"engine": "CYCLES"}))
    subject = scene.view_layers[0]
    subject.name = "Hero"
    for name in ("Characters", "Set", "Atmosphere", "Holdouts", "Reflections"):
        scene.view_layers.new(name)
    for layer in scene.view_layers:
        chosen = routing.struct(layer)
        chosen.split = FileSplit.CLASSES.name
        chosen.totals = {Family.DIFFUSE.name}
        chosen.derived = {Derived.DEPTH_MAP.name}

    path = settled(OutputPath.of(scene, "{layer}/{pass}/{frame:4}", folder=render_output_directory))
    settled(FileOutputs.set_up(addon, scene, path))
    tree = FileOutputs.ownership.find(addon.manifest.id, source=scene).value
    edited = routing.struct(subject)

    def outputs_by_layer() -> dict[bpy.types.CompositorNodeOutputFile, tuple[str, tuple[str, ...]]]:
        return {
            node: (labels.layer, tuple(name for _, name in items))
            for node in tree.nodes
            if isinstance(node, bpy.types.CompositorNodeOutputFile)
            for labels, items in (settled(FileItems.read(node, addon.manifest.id)),)
            if labels is not None
        }

    target = Ok(path)

    def reconcile() -> bool:
        return settled(FileOutputs.reconcile(addon, scene, target))

    def split_delivery() -> None:
        edited.split = FileSplit.CLASSES.name
        reconcile()
        edited.split = FileSplit.PASSES.name

    unchanged = {node.as_pointer(): data for node, data in outputs_by_layer().items() if data[0] != subject.name}
    with no_datablock_leaks():
        assert benchmark.pedantic(reconcile, setup=split_delivery, rounds=30, warmup_rounds=2)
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
