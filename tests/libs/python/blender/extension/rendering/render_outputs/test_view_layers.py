"""Persist native view-layer changes and reconcile compositor pass routing."""

import datetime
from pathlib import Path

import bpy
from expression import Ok, Some
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.compositing.render_layers.routing import RoutingRow
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.enums import enum_flag
from rasm.datablocks.rna.writes import written
from rasm.nodes.trees.links import endpoints
from rasm.records.faults import Reason
from rasm.render_outputs.paths.templates import OutputPath, ScenePaths
from rasm.render_outputs.view_layers.collections import collection_state, view_layer_split
from rasm.render_outputs.view_layers.freestyle import FREESTYLE, freestyle_copy
from rasm.render_outputs.view_layers.passes import Family, PassFlags, PassRequest, required
from rasm.render_outputs.view_layers.tags import LAYER_TAG
from rasm.render_sessions.editors.view_layers import LAYERS, view_layer_override, view_layer_rename, view_layer_solo, view_layer_tint
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_view_layer_split_isolates_top_level_collections_is_idempotent_and_persists_across_reload(registered: Registered, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Persist collection isolation without creating duplicates on repeat."""
    active = registered((LAYERS,))
    names = ("Hero", "Props", "Env")
    for name in names:
        scene.collection.children.link(bpy.data.collections.new(name))

    def flags(scene: bpy.types.Scene) -> dict[tuple[str, str], bool]:
        return {(name, child.collection.name): child.indirect_only for name in names for child in scene.view_layers[name].layer_collection.children if child.collection.name in names}

    split = {"others": "indirect_only"}
    expected = {(target, source): source != target for target in names for source in names}
    settled(call_operator(active.name(bpy.types.Operator, view_layer_split.key), split))
    assert flags(scene) == expected
    before = tuple(scene.view_layers)
    refused(call_operator(active.name(bpy.types.Operator, view_layer_split.key), split), Reason.FAILED)
    assert tuple(scene.view_layers) == before
    assert flags(blend_file.reload()) == expected


def test_view_layer_rename_handles_cyclic_swap_and_solo_tint_override_and_restrictions(registered: Registered, scene: bpy.types.Scene) -> None:
    """Preserve layer identities through cyclic renames and scoped editor operations."""
    active = registered((LAYERS, collection_state))
    first = scene.view_layers[0]
    first.name = "02_Shot"
    second = scene.view_layers.new("03_Shot")
    third = scene.view_layers.new("01_Shot")

    settled(call_operator(active.name(bpy.types.Operator, view_layer_rename.key), {"template": "{order:2}_{layer}", "scope": "SCENE"}))
    assert tuple((layer, layer.name) for layer in scene.view_layers) == ((first, "01_Shot"), (second, "02_Shot"), (third, "03_Shot"))

    with bpy.context.temp_override(scene=scene, view_layer=second):
        settled(call_operator(active.name(bpy.types.Operator, view_layer_solo.key), {}))
    assert [layer.use for layer in scene.view_layers] == [False, True, False]
    third.use = True

    with bpy.context.temp_override(scene=scene, view_layer=first):
        settled(call_operator(active.name(bpy.types.Operator, view_layer_override.key), {"setup": "CLAY"}))
        assert first.material_override is not None
        settled(call_operator(active.name(bpy.types.Operator, view_layer_override.key), {"setup": "CLAY"}))
        assert scene.view_layers[first.name].material_override is None

    parent_col = bpy.data.collections.new("ParentCol")
    child_col = bpy.data.collections.new("ChildCol")
    sibling_col = bpy.data.collections.new("SiblingCol")
    parent_col.children.link(child_col)
    scene.collection.children.link(parent_col)
    scene.collection.children.link(sibling_col)

    settled(call_operator(active.name(bpy.types.Operator, view_layer_tint.key), {"palette": "WONG"}))
    tagged = settled(LAYER_TAG.bound(active))
    assert len({tuple(round(float(channel), 4) for channel in tagged.struct(layer).color) for layer in scene.view_layers}) == 3

    settled(call_operator(active.name(bpy.types.Operator, collection_state.key), {"layer": first.name, "collection": parent_col.session_uid, "flag": "exclude", "value": True, "extent": "CHILDREN"}))
    parent_lc = first.layer_collection.children["ParentCol"]
    assert parent_lc.exclude
    assert parent_lc.children["ChildCol"].exclude
    assert not first.layer_collection.children["SiblingCol"].exclude

    settled(call_operator(active.name(bpy.types.Operator, collection_state.key), {"layer": first.name, "collection": sibling_col.session_uid, "flag": "holdout", "value": True, "extent": "ISOLATE"}))
    assert first.layer_collection.children["SiblingCol"].holdout
    assert not parent_lc.holdout


def test_pass_flags_routing_two_pass_reconciliation_and_cryptomatte_name_refusal(registered: Registered, scene: bpy.types.Scene, render_output_directory: Path, tmp_path: Path) -> None:
    """Wire native passes and preserve the routing graph after a rejected Cryptomatte name."""
    all_flags = PassFlags.of()
    flag_ids = {flag.prop.identifier for _, flag in all_flags.every}
    assert "use_pass_bloom" not in flag_ids
    assert "denoising_store_passes" in flag_ids
    assert "denoising_pass_use_albedo_roughness_weighting" not in flag_ids

    routing_row = RoutingRow()
    paths_ext = ScenePaths()
    active = registered((paths_ext, routing_row))
    routing = settled(RoutingRow.bound(active))
    layer = scene.view_layers[0]
    layer_routing = routing.routing.struct(layer)
    scene.render.engine = "BLENDER_EEVEE"
    listing = routing.listing()
    settled(listing.applied(bpy.context, listing.preset.stock["eevee_material_rebuild"]))
    assert Family.TRANSMISSION in enum_flag(Family, layer_routing.totals)
    denoising = settled(PassRequest.denoising(layer.name, engine=scene.render.engine))
    settled(required(scene, bpy.context, (denoising,)))
    assert layer.eevee.denoising_store_passes

    settled(written(scene.render, ("engine",), "CYCLES"))
    outputs = routing.pathed.attached.struct(scene)
    outputs.template = "{layer}/{pass}/{frame:4}"
    day = datetime.date(2026, 5, 1)
    explicit = settled(OutputPath.of(outputs, scene, (render_output_directory.as_posix(), render_output_directory), Some(tmp_path / "shot_01.blend"), day))
    layer_routing.split = "CLASSES"
    layer_routing.totals = {"DIFFUSE"}
    layer_routing.derived = {"DEPTH_MAP"}

    settled(routing.placed(scene, explicit))
    tree = routing.held(scene)
    assert tree.is_some()
    (source,) = (node for node in tree.value.nodes if isinstance(node, bpy.types.CompositorNodeRLayers))
    assert (source.scene, source.layer) == (scene, layer.name)
    before = set(map(endpoints, tree.value.links))
    destinations = {node for node in tree.value.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile)}
    assert destinations
    assert destinations <= {target for _, _, target, _ in before}
    assert any(origin == source and outlet.name == "Depth" for origin, outlet, _, _ in before)
    assert layer.use_pass_z
    assert layer.use_pass_diffuse_direct

    bad_obj = bpy.data.objects.new("Bad, Name", bpy.data.meshes.new("BadMesh"))
    scene.collection.objects.link(bad_obj)
    layer_routing.ids = {"OBJECT"}
    refused(routing.reconciled(scene, bpy.context, Ok(explicit)), Reason.INVALID)
    assert routing.held(scene) == tree
    assert set(map(endpoints, tree.value.links)) == before
    assert not layer.use_pass_cryptomatte_object


def test_freestyle_copy_propagates_settings_linesets_and_style_modifiers(registered: Registered, scene: bpy.types.Scene) -> None:
    """Copy ordered line sets and independent styles to used layers."""
    active = registered((FREESTYLE,))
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
        settled(call_operator(active.name(bpy.types.Operator, freestyle_copy.key), {}))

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
