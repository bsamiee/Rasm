"""View layer operations (`view_layer_split` with `.blend` persistence, cyclic `view_layer_rename`, `view_layer_solo`, `view_layer_override`, `collection_state`), pass flags & `RoutingRow` reconciliation, Cryptomatte ID validation, and `freestyle_copy`."""

from collections.abc import Callable, Mapping
import datetime
from pathlib import Path

import bpy
from expression import Some
import pytest

from rasm.blender_host.plugin import Registered
from rasm.testing import refused, settled
from rasm_extension import render
from rasm_extension.data import Identity, written
from rasm_extension.settings import Attachment
from rasm_records import Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_view_layer_split_isolates_top_level_collections_is_idempotent_and_persists_across_reload(
    registered: Registered, call_op: Callable[[Identity, str, Mapping[str, object]], Outcome[frozenset[str]]], scene: bpy.types.Scene, tmp_path: Path
) -> None:
    """`view_layer_split` creates one isolated view layer per top-level collection, stays idempotent on repeat, and survives `.blend` save/reopen."""
    active = registered((render.LAYERS,))
    for name in ("Hero", "Props", "Env"):
        scene.collection.children.link(bpy.data.collections.new(name))

    settled(call_op(active, render.view_layer_split.key, {"others": "indirect_only"}))
    assert {"Hero", "Props", "Env"} <= {layer.name for layer in scene.view_layers}

    for target in ("Hero", "Props", "Env"):
        flags = {child.collection.name: child.indirect_only for child in scene.view_layers[target].layer_collection.children}
        assert flags[target] is False
        assert all(flags[other] is True for other in ("Hero", "Props", "Env") if other != target)

    count_before = len(scene.view_layers)
    refused(call_op(active, render.view_layer_split.key, {"others": "indirect_only"}), Reason.FAILED)
    assert len(scene.view_layers) == count_before

    blend = tmp_path / "split_layers.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
    assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
    reloaded = bpy.context.scene
    assert reloaded is not None
    assert {"Hero", "Props", "Env"} <= {layer.name for layer in reloaded.view_layers}
    hero_flags = {child.collection.name: child.indirect_only for child in reloaded.view_layers["Hero"].layer_collection.children}
    assert (hero_flags["Hero"], hero_flags["Props"], hero_flags["Env"]) == (False, True, True)


def test_view_layer_rename_handles_cyclic_swap_and_solo_tint_override_and_restrictions(
    registered: Registered, call_op: Callable[[Identity, str, Mapping[str, object]], Outcome[frozenset[str]]], scene: bpy.types.Scene
) -> None:
    """`view_layer_rename` breaks A->B->C->A rename cycles via SCC condensation, `view_layer_solo` isolates `use`, `view_layer_tint` tags collections, and `collection_state` applies `CHILDREN`/`ISOLATE`."""
    active = registered((render.LAYERS, render.collection_state))
    first = scene.view_layers[0]
    first.name = "02_Shot"
    second = scene.view_layers.new("03_Shot")
    third = scene.view_layers.new("01_Shot")

    settled(call_op(active, render.view_layer_rename.key, {"template": "{order:2}_{layer}", "scope": "SCENE"}))
    assert [layer.name for layer in scene.view_layers] == ["01_Shot", "02_Shot", "03_Shot"]

    with bpy.context.temp_override(scene=scene, view_layer=second):
        settled(call_op(active, render.view_layer_solo.key, {}))
    assert [layer.use for layer in scene.view_layers] == [False, True, False]
    third.use = True

    with bpy.context.temp_override(scene=scene, view_layer=first):
        settled(call_op(active, render.view_layer_override.key, {"setup": "CLAY"}))
        assert first.material_override is not None
        settled(call_op(active, render.view_layer_override.key, {"setup": "CLAY"}))
        assert first.material_override is None

    parent_col = bpy.data.collections.new("ParentCol")
    child_col = bpy.data.collections.new("ChildCol")
    sibling_col = bpy.data.collections.new("SiblingCol")
    parent_col.children.link(child_col)
    scene.collection.children.link(parent_col)
    scene.collection.children.link(sibling_col)

    settled(call_op(active, render.view_layer_tint.key, {"palette": "WONG"}))
    layer_tag = next(prereq for row in render.LAYERS.rows if hasattr(row, "prerequisites") for prereq in row.prerequisites if isinstance(prereq, Attachment))
    tagged = settled(layer_tag.bound(active))
    assert len({tuple(round(float(channel), 4) for channel in tagged.struct(layer).color) for layer in scene.view_layers}) == 3

    settled(call_op(active, render.collection_state.key, {"layer": first.name, "collection": parent_col.session_uid, "flag": "exclude", "value": True, "extent": "CHILDREN"}))
    parent_lc = first.layer_collection.children["ParentCol"]
    assert parent_lc.exclude is True
    assert parent_lc.children["ChildCol"].exclude is True
    assert first.layer_collection.children["SiblingCol"].exclude is False

    settled(call_op(active, render.collection_state.key, {"layer": first.name, "collection": sibling_col.session_uid, "flag": "holdout", "value": True, "extent": "ISOLATE"}))
    assert first.layer_collection.children["SiblingCol"].holdout is True
    assert parent_lc.holdout is False


def test_pass_flags_routing_two_pass_reconciliation_and_cryptomatte_name_refusal(registered: Registered, scene: bpy.types.Scene, render_output_dir: Path, tmp_path: Path) -> None:
    """`PassFlags` discovers live flags, `RoutingRow.reconciled` creates Render Layers + File Output nodes & AOVs, and Cryptomatte refuses comma/whitespace object names."""
    routing_row = render.RoutingRow()
    paths_ext = render.ScenePaths()
    active = registered((paths_ext, routing_row))
    routing = settled(render.RoutingRow.bound(active))

    settled(written(scene.render, ("engine",), "CYCLES"))
    outputs = routing.pathed.attached.struct(scene)
    outputs.template = "{layer}/{pass}/{frame:4}"
    day = datetime.date(2026, 5, 1)
    explicit = settled(render.OutputPath.of(outputs, scene, (render_output_dir.as_posix(), render_output_dir), Some(tmp_path / "shot_01.blend"), day))
    layer = scene.view_layers[0]
    layer_routing = routing.routing.struct(layer)
    layer_routing.split = "CLASSES"
    layer_routing.totals = {"DIFFUSE"}
    layer_routing.derived = {"DEPTH_MAP"}

    settled(routing.placed(scene, explicit))
    tree = routing.held(scene)
    assert tree.is_some()
    assert len([node for node in tree.value.nodes if isinstance(node, bpy.types.CompositorNodeRLayers)]) == 1
    assert len([node for node in tree.value.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile)]) >= 1
    assert layer.use_pass_z is True
    assert layer.use_pass_diffuse_direct is True

    bad_obj = bpy.data.objects.new("Bad, Name", bpy.data.meshes.new("BadMesh"))
    scene.collection.objects.link(bad_obj)
    layer_routing.ids = {"OBJECT"}
    refused(routing.reconciled(scene, bpy.context, render.OutputPath.of(outputs, scene, (render_output_dir.as_posix(), render_output_dir), Some(tmp_path / "shot_01.blend"), day)), Reason.INVALID)


def test_freestyle_copy_propagates_settings_linesets_and_style_modifiers(
    registered: Registered, call_op: Callable[[Identity, str, Mapping[str, object]], Outcome[frozenset[str]]], scene: bpy.types.Scene
) -> None:
    """`freestyle_copy` clones Freestyle settings, line sets, and line style modifiers from the active view layer to every other used view layer."""
    active = registered((render.FREESTYLE,))
    src = scene.view_layers[0]
    dst = scene.view_layers.new("TargetLayer")
    src.use_freestyle = True
    src.freestyle_settings.crease_angle = 1.25
    lineset = src.freestyle_settings.linesets.new("Outline")
    lineset.select_silhouette = True
    lineset.select_border = False
    lineset.linestyle.thickness = 4.5
    lineset.linestyle.color_modifiers.new(name="DepthTint", type="DISTANCE_FROM_CAMERA")

    with bpy.context.temp_override(scene=scene, view_layer=src):
        settled(call_op(active, render.freestyle_copy.key, {}))

    assert dst.freestyle_settings.crease_angle == pytest.approx(1.25)
    assert "Outline" in dst.freestyle_settings.linesets
    copied = dst.freestyle_settings.linesets["Outline"]
    assert copied.select_border is False
    assert copied.linestyle.thickness == pytest.approx(4.5)
    (modifier,) = copied.linestyle.color_modifiers
    assert modifier.name == "DepthTint"
    assert isinstance(modifier, bpy.types.LineStyleColorModifier_DistanceFromCamera)
