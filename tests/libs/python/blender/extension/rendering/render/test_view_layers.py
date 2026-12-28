"""Persist native view-layer changes and reconcile the files their passes go to."""

from pathlib import Path

import bpy
from expression import Ok
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.enums import enum_flag
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.links import endpoints
from rasm.records.faults import Outcome, Reason
from rasm.render.files.controls import FileOutputs
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.view_layers.controls import collection_state, freestyle_copy, LayerControls, view_layer_rename, view_layer_solo, view_layer_split, view_layer_tint
from rasm.render.view_layers.passes import enable_passes, Family, PassFlags, PassRequest
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_view_layer_split_isolates_top_level_collections_is_idempotent_and_persists_across_reload(registered: Registered, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Persist collection isolation without creating duplicates on repeat."""
    split = registered((LayerControls(),)).name(bpy.types.Operator, view_layer_split.key)
    names = ("Hero", "Props", "Env")
    for name in names:
        scene.collection.children.link(bpy.data.collections.new(name))

    def flags(scene: bpy.types.Scene) -> dict[tuple[str, str], bool]:
        return {(name, child.collection.name): child.indirect_only for name in names for child in scene.view_layers[name].layer_collection.children if child.collection.name in names}

    expected = {(target, source): source != target for target in names for source in names}
    settled(call_operator(split, {"others": "indirect_only"}))
    assert flags(scene) == expected
    before = tuple(scene.view_layers)
    refused(call_operator(split, {"others": "indirect_only"}), Reason.FAILED)
    assert tuple(scene.view_layers) == before
    assert flags(blend_file.reload()) == expected


def test_view_layer_rename_handles_cyclic_swap_and_solo_tint_override_and_restrictions(registered: Registered, scene: bpy.types.Scene) -> None:
    """Preserve layer identities through cyclic renames and scoped editor operations."""
    controls = LayerControls()
    addon = registered((controls,))
    first = scene.view_layers[0]
    first.name = "02_Shot"
    second = scene.view_layers.new("03_Shot")
    third = scene.view_layers.new("01_Shot")

    def called(key: str, /, **properties: OperatorValue) -> Outcome[object]:
        return call_operator(addon.name(bpy.types.Operator, key), properties)

    settled(called(view_layer_rename.key, template="{order:2}_{layer}", scope="SCENE"))
    assert tuple((layer, layer.name) for layer in scene.view_layers) == ((first, "01_Shot"), (second, "02_Shot"), (third, "03_Shot"))

    with bpy.context.temp_override(scene=scene, view_layer=second):
        settled(called(view_layer_solo.key))
    assert [layer.use for layer in scene.view_layers] == [False, True, False]
    third.use = True

    with bpy.context.temp_override(scene=scene, view_layer=first):
        settled(called(controls.override.key, setup="CLAY"))
        assert first.material_override is not None
        settled(called(controls.override.key, setup="CLAY"))
        assert scene.view_layers[first.name].material_override is None

    parent_col = bpy.data.collections.new("ParentCol")
    child_col = bpy.data.collections.new("ChildCol")
    sibling_col = bpy.data.collections.new("SiblingCol")
    parent_col.children.link(child_col)
    scene.collection.children.link(parent_col)
    scene.collection.children.link(sibling_col)

    settled(called(view_layer_tint.key, palette="WONG"))
    tagged = settled(controls.attachment.bound(addon))
    assert len({tuple(round(float(channel), 4) for channel in tagged.struct(layer).color) for layer in scene.view_layers}) == 3

    settled(called(collection_state.key, layer=first.name, collection=parent_col.session_uid, flag="exclude", value=True, extent="CHILDREN"))
    parent_lc = first.layer_collection.children["ParentCol"]
    assert parent_lc.exclude
    assert parent_lc.children["ChildCol"].exclude
    assert not first.layer_collection.children["SiblingCol"].exclude

    settled(called(collection_state.key, layer=first.name, collection=sibling_col.session_uid, flag="holdout", value=True, extent="ISOLATE"))
    assert first.layer_collection.children["SiblingCol"].holdout
    assert not parent_lc.holdout


def test_pass_flags_routing_two_pass_reconciliation_and_cryptomatte_name_refusal(registered: Registered, scene: bpy.types.Scene, render_output_directory: Path) -> None:
    """Wire native passes and preserve the routing graph after a path two files would share and a rejected Cryptomatte name."""
    flag_ids = {flag.prop.identifier for _, flag in PassFlags.of().every}
    assert "use_pass_bloom" not in flag_ids
    assert "denoising_store_passes" in flag_ids
    assert "denoising_pass_use_albedo_roughness_weighting" not in flag_ids

    active = registered((ScenePaths(), FileOutputs()))
    layer = scene.view_layers[0]
    layer_routing = settled(FileOutputs.settings.read(active, layer))
    scene.render.engine = "BLENDER_EEVEE"
    listing = settled(FileOutputs.presets(active))
    settled(listing.apply(active, bpy.context, listing.preset.stock["EEVEE Material Rebuild"]))
    assert Family.TRANSMISSION in enum_flag(Family, layer_routing.totals)
    settled(enable_passes(scene, (PassRequest.denoising(),)))
    assert layer.eevee.denoising_store_passes

    settled(write(scene.render, {"engine": "CYCLES"}))
    shared, explicit = (settled(OutputPath.of(scene, template, folder=render_output_directory)) for template in ("{layer}/{frame:4}", "{layer}/{pass}/{frame:4}"))
    layer_routing.split = "PASSES"
    layer_routing.totals = {"DIFFUSE"}
    layer_routing.derived = {"DEPTH_MAP"}

    def outputs(tree: bpy.types.NodeTree) -> tuple[bpy.types.CompositorNodeOutputFile, ...]:
        return tuple(node for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))

    settled(FileOutputs.reconcile(active, scene, Ok(explicit)))
    tree = FileOutputs.ownership.find(active.manifest.id, source=scene)
    assert tree.is_some()
    assert {node.file_name for node in outputs(tree.value)} == {""}
    assert {f"{layer.name}/Image/####", f"{layer.name}/Depth/####"} <= {item.name for node in outputs(tree.value) for item in node.file_output_items}

    layer_routing.split = "CLASSES"
    refused(FileOutputs.reconcile(active, scene, Ok(shared)), BlenderReason.REQUIRED)
    settled(FileOutputs.reconcile(active, scene, Ok(explicit)))
    (source,) = (node for node in tree.value.nodes if isinstance(node, bpy.types.CompositorNodeRLayers))
    assert (source.scene, source.layer) == (scene, layer.name)
    before = set(map(endpoints, tree.value.links))
    destinations = set(outputs(tree.value))
    assert {node.file_name for node in destinations} == {f"{layer.name}/beauty/####", f"{layer.name}/data/####"}
    assert destinations <= {target for _, _, target, _ in before}
    assert any(origin == source and outlet.name == "Depth" for origin, outlet, _, _ in before)
    assert layer.use_pass_z
    assert layer.use_pass_diffuse_direct

    bad_obj = bpy.data.objects.new("Bad, Name", bpy.data.meshes.new("BadMesh"))
    scene.collection.objects.link(bad_obj)
    layer_routing.ids = {"OBJECT"}
    refused(FileOutputs.reconcile(active, scene, Ok(explicit)), Reason.INVALID)
    assert FileOutputs.ownership.find(active.manifest.id, source=scene) == tree
    assert set(map(endpoints, tree.value.links)) == before
    assert not layer.use_pass_cryptomatte_object


def test_freestyle_copy_propagates_settings_linesets_and_style_modifiers(registered: Registered, scene: bpy.types.Scene) -> None:
    """Copy ordered line sets and independent styles to used layers."""
    addon = registered((LayerControls(),))
    src = scene.view_layers[0]
    dst = scene.view_layers.new("TargetLayer")
    unused = scene.view_layers.new("Unused")
    unused.use = False
    unused_sets = tuple(item.name for item in unused.freestyle_settings.linesets)
    dst.freestyle_settings.linesets.new("Stale")
    src.use_freestyle = True
    src.freestyle_settings.crease_angle = 1.25
    lineset = src.freestyle_settings.linesets.new("Outline")
    lineset.select_silhouette = True
    lineset.select_border = False
    lineset.linestyle.thickness = 4.5
    lineset.linestyle.color_modifiers.new(name="DepthTint", type="DISTANCE_FROM_CAMERA")

    with bpy.context.temp_override(scene=scene, view_layer=src):
        settled(call_operator(addon.name(bpy.types.Operator, freestyle_copy.key), {}))

    assert dst.freestyle_settings.crease_angle == pytest.approx(1.25)
    assert tuple(dst.freestyle_settings.linesets.keys()) == tuple(src.freestyle_settings.linesets.keys())
    copied = dst.freestyle_settings.linesets["Outline"]
    assert tuple(unused.freestyle_settings.linesets.keys()) == unused_sets
    assert not copied.select_border
    assert copied.linestyle.thickness == pytest.approx(4.5)
    (modifier,) = copied.linestyle.color_modifiers
    assert modifier.name == "DepthTint"
    assert isinstance(modifier, bpy.types.LineStyleColorModifier_DistanceFromCamera)
    lineset.linestyle.thickness = 2.0
    assert copied.linestyle.thickness == pytest.approx(4.5)
