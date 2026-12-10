"""View layer operations (`view_layer_split` with `.blend` persistence, cyclic `view_layer_rename`, `view_layer_solo`, `view_layer_override`, `collection_state`), pass flags & `RoutingRow` reconciliation, Cryptomatte ID validation, and `freestyle_copy`."""

import datetime
from pathlib import Path

import bpy
from expression import Some
import pytest
from rasm_blender_testing.plugin import Registered

from rasm_extension.commands.operators import called
from rasm_extension.data import Identity
from rasm_extension.render import (
    collection_state,
    CryptomatteKind,
    Derived,
    Family,
    FREESTYLE,
    freestyle_copy,
    LAYERS,
    OutputPath,
    PassFlags,
    PassRequest,
    RoutingRow,
    ScenePaths,
    view_layer_override,
    view_layer_rename,
    view_layer_solo,
    view_layer_split,
    view_layer_tint,
)
from rasm_records import Reason
from rasm_testing import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _op(active: Identity, key: str) -> object:
    return getattr(getattr(bpy.ops, active.manifest.id), key)


def test_view_layer_split_isolates_top_level_collections_is_idempotent_and_persists_across_reload(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`view_layer_split` creates one isolated view layer per top-level collection, stays idempotent on repeat, and survives `.blend` save/reopen."""
    active = registered((LAYERS,))
    for name in ("Hero", "Props", "Env"):
        col = bpy.data.collections.new(name)
        scene.collection.children.link(col)

    op = _op(active, view_layer_split.key)
    assert settled(called(op, {"others": "indirect_only"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert {"Hero", "Props", "Env"} <= {layer.name for layer in scene.view_layers}

    for target in ("Hero", "Props", "Env"):
        layer = scene.view_layers[target]
        flags = {child.collection.name: child.indirect_only for child in layer.layer_collection.children}
        assert flags[target] is False
        assert all(flags[other] is True for other in ("Hero", "Props", "Env") if other != target)

    count_before = len(scene.view_layers)
    refused(called(op, {"others": "indirect_only"}), Reason.FAILED)  # type: ignore[arg-type]
    assert len(scene.view_layers) == count_before

    blend = tmp_path / "split_layers.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
    assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
    reloaded = bpy.context.scene
    assert reloaded is not None
    assert {"Hero", "Props", "Env"} <= {layer.name for layer in reloaded.view_layers}
    hero_flags = {child.collection.name: child.indirect_only for child in reloaded.view_layers["Hero"].layer_collection.children}
    assert hero_flags["Hero"] is False
    assert hero_flags["Props"] is True
    assert hero_flags["Env"] is True


def test_view_layer_rename_handles_cyclic_swap_and_solo_tint_override_and_restrictions(registered: Registered, scene: bpy.types.Scene) -> None:
    """`view_layer_rename` breaks A->B->C->A rename cycles via SCC condensation, `view_layer_solo` isolates `use`, and `collection_state` applies `ONE`/`CHILDREN`/`ISOLATE`."""
    active = registered((LAYERS, collection_state))
    first = scene.view_layers[0]
    first.name = "02_Shot"
    second = scene.view_layers.new("03_Shot")
    third = scene.view_layers.new("01_Shot")

    assert settled(called(_op(active, view_layer_rename.key), {"template": "{order:2}_{layer}", "scope": "SCENE"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert [layer.name for layer in scene.view_layers] == ["01_Shot", "02_Shot", "03_Shot"]

    with bpy.context.temp_override(scene=scene, view_layer=second):
        assert settled(called(_op(active, view_layer_solo.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert [layer.use for layer in scene.view_layers] == [False, True, False]
    third.use = True

    assert settled(called(_op(active, view_layer_tint.key), {"palette": "WONG"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]

    with bpy.context.temp_override(scene=scene, view_layer=first):
        assert settled(called(_op(active, view_layer_override.key), {"setup": "CLAY"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
        assert first.material_override is not None
        assert settled(called(_op(active, view_layer_override.key), {"setup": "CLAY"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
        assert first.material_override is None

    parent_col = bpy.data.collections.new("ParentCol")
    child_col = bpy.data.collections.new("ChildCol")
    sibling_col = bpy.data.collections.new("SiblingCol")
    parent_col.children.link(child_col)
    scene.collection.children.link(parent_col)
    scene.collection.children.link(sibling_col)

    state_op = _op(active, collection_state.key)
    assert settled(called(state_op, {"layer": first.name, "collection": parent_col.session_uid, "flag": "exclude", "value": True, "extent": "CHILDREN"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    parent_lc = first.layer_collection.children["ParentCol"]
    assert parent_lc.exclude is True
    assert parent_lc.children["ChildCol"].exclude is True
    assert first.layer_collection.children["SiblingCol"].exclude is False

    assert settled(called(state_op, {"layer": first.name, "collection": sibling_col.session_uid, "flag": "holdout", "value": True, "extent": "ISOLATE"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert first.layer_collection.children["SiblingCol"].holdout is True
    assert parent_lc.holdout is False


def test_pass_flags_routing_two_pass_reconciliation_and_cryptomatte_name_refusal(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`PassFlags` discovers live flags, `RoutingRow.reconciled` creates Render Layers + File Output nodes & AOVs, and Cryptomatte refuses comma/whitespace object names."""
    routing_row = RoutingRow()
    paths_ext = ScenePaths()
    active = registered((paths_ext, routing_row))
    routing = settled(RoutingRow.bound(active))

    flags = PassFlags.of()
    assert flags.every
    assert flags.enabled_for(Family.DIFFUSE, Derived.DEPTH_MAP, CryptomatteKind.OBJECT)
    assert PassRequest.depth(scene.view_layers[0].name, precise=True).precise is True
    assert PassRequest.indexed(scene.view_layers[0].name, CryptomatteKind.OBJECT).condition.is_some()
    assert PassRequest.matted(scene.view_layers[0].name, CryptomatteKind.MATERIAL).condition.is_some()

    scene.render.engine = "CYCLES"
    out_dir = tmp_path / "routed"
    out_dir.mkdir()
    assert bpy.context.preferences is not None
    prior_out = bpy.context.preferences.filepaths.render_output_directory
    bpy.context.preferences.filepaths.render_output_directory = str(out_dir)
    try:
        outputs = routing.pathed.attached.struct(scene)
        outputs.template = "{layer}/{pass}/{frame:4}"
        day = datetime.date(2026, 5, 1)
        explicit = settled(OutputPath.of(outputs, scene, (out_dir.as_posix(), out_dir), Some(tmp_path / "shot_01.blend"), day))
        layer = scene.view_layers[0]
        layer_routing = routing.routing.struct(layer)
        layer_routing.split = "CLASSES"
        layer_routing.totals = {"DIFFUSE"}
        layer_routing.derived = {"DEPTH_MAP"}

        settled(routing.placed(scene, explicit))
        tree = routing.held(scene)
        assert tree.is_some()
        rl_nodes = [node for node in tree.value.nodes if isinstance(node, bpy.types.CompositorNodeRLayers)]
        fo_nodes = [node for node in tree.value.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile)]
        assert len(rl_nodes) == 1
        assert len(fo_nodes) >= 1
        assert layer.use_pass_z is True
        assert layer.use_pass_diffuse_direct is True

        bad_mesh = bpy.data.meshes.new("BadMesh")
        bad_obj = bpy.data.objects.new("Bad, Name", bad_mesh)
        scene.collection.objects.link(bad_obj)
        layer_routing.ids = {"OBJECT"}
        refused(routing.reconciled(scene, bpy.context, OutputPath.of(outputs, scene, (out_dir.as_posix(), out_dir), Some(tmp_path / "shot_01.blend"), day)), Reason.INVALID)
    finally:
        bpy.context.preferences.filepaths.render_output_directory = prior_out


def test_freestyle_copy_propagates_settings_linesets_and_style_modifiers(registered: Registered, scene: bpy.types.Scene) -> None:
    """`freestyle_copy` clones Freestyle settings, line sets, and line style modifiers from the active view layer to every other used view layer."""
    active = registered((FREESTYLE,))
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
        assert settled(called(_op(active, freestyle_copy.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]

    assert dst.freestyle_settings.crease_angle == pytest.approx(1.25)
    assert "Outline" in dst.freestyle_settings.linesets
    copied = dst.freestyle_settings.linesets["Outline"]
    assert copied.select_border is False
    assert copied.linestyle.thickness == pytest.approx(4.5)
    assert [(m.name, m.type) for m in copied.linestyle.color_modifiers] == [("DepthTint", "DISTANCE_FROM_CAMERA")]
