"""RNA `path_from_id` fallbacks, `LEADING`/`GATED` write rules, ghost-IDProp prevention, float32/UTF-8 bounds, `Snapshot` refinement/resizing/projection, and 3-way `Recovery` restoration."""

from typing import Annotated

import bpy
from expression import NOTHING, Some
import numpy
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import storable_floats, storable_text
from rasm.datablocks.rna.structs import path_from_id, PropertyCollection
from rasm.datablocks.rna.values import is_stored
from rasm.datablocks.rna.writes import assigned, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _RowItem(bpy.types.PropertyGroup):
    """Runtime collection row for snapshot resize tests."""

    label: Annotated[str, bpy.props.StringProperty(default="")]
    value: Annotated[int, bpy.props.IntProperty(default=0)]


class _RuntimeSettings(bpy.types.PropertyGroup):
    """Runtime scene settings verifying ghost-IDProp prevention and collection resizing."""

    flag: Annotated[bool, bpy.props.BoolProperty(default=False)]
    rows: Annotated[PropertyCollection[_RowItem], bpy.props.CollectionProperty(type=_RowItem)]


# --- [TESTS] ----------------------------------------------------------------------------


def test_id_path_handles_rna_ancestors_fallback(scene: bpy.types.Scene) -> None:
    """`path_from_id` resolves `Scene`, `CurveMapping`, and `Stereo3dFormat` (which lack native `path_from_id`) via `rna_ancestors()`."""
    assert path_from_id(scene) == Some(())
    assert scene.view_settings.curve_mapping is not None
    assert path_from_id(scene.view_settings.curve_mapping) == Some(("view_settings", "curve_mapping"))
    assert path_from_id(scene.render.image_settings.stereo_3d_format) == Some(("render", "image_settings", "stereo_3d_format"))


def test_descriptor_leading_order_gated_governors_and_no_ghost_idprops(registered: Registered, scene: bpy.types.Scene) -> None:
    """`assigned` writes `LEADING` fields before dependent fields, `GATED` hides override-only members until active, and `Descriptor.saved` creates zero ghost IDProps."""
    img = scene.render.image_settings
    img.color_management = "FOLLOW_SCENE"
    assert not any(desc.prop.identifier == "linear_colorspace_settings" for desc in Descriptor.saved(img))
    assert any(desc.prop.identifier == "linear_colorspace_settings" for desc in Descriptor.saved(img, inactive=True))

    settled(assigned(img, {("color_depth",): "32", ("file_format",): "OPEN_EXR", ("media_type",): "IMAGE", ("color_management",): "OVERRIDE"}))
    assert (img.file_format, img.color_depth, img.color_management) == ("OPEN_EXR", "32", "OVERRIDE")
    assert any(desc.prop.identifier == "linear_colorspace_settings" for desc in Descriptor.saved(img))

    attachment = Attachment(key="ghost_probe", form=_RuntimeSettings, owner=bpy.types.Scene)
    active = registered((attachment,))
    prop_name = active.identifier(attachment.key)
    assert not any(desc.prop.identifier == prop_name for desc in Descriptor.saved(scene, owned=active.owns))
    assert not is_stored(scene, prop_name)
    assert not scene.is_property_set(prop_name, ghost=False)


def test_descriptor_float32_equality_and_string_nul_and_utf8_byte_bounds(scene: bpy.types.Scene) -> None:
    """Float comparison uses float32 bit patterns, out-of-range floats refuse `OUTSIDE`, and strings reject NUL and UTF-8 overflow."""
    gamma = Descriptor.of(bpy.types.ColorManagedViewSettings, ("gamma",), bpy.types.FloatProperty)
    val = float(numpy.float32(1.2345679))
    assert gamma.equal(val, 1.2345679012345678)
    assert not gamma.equal(val, 1.2345)
    refused(storable_floats(gamma.prop, -10.0), Reason.OUTSIDE)

    name_prop = Descriptor.of(bpy.types.ID, ("name",), bpy.types.StringProperty).prop
    assert name_prop.length_max > 0
    refused(storable_text(name_prop, "bad\x00name"), Reason.OUTSIDE)
    too_long_utf8 = "\u00e9" * (name_prop.length_max // 2 + 1)
    refused(storable_text(name_prop, too_long_utf8), Reason.OUTSIDE)
    exact_fit = "a" * (name_prop.length_max - 1)
    assert settled(storable_text(name_prop, exact_fit)) == exact_fit

    assert settled(written(scene, ("frame_start",), 5)) == Some(1)
    assert settled(written(scene, ("frame_start",), 5)) == NOTHING

    snap_flags = Descriptor.of(bpy.types.ToolSettings, ("snap_elements_base",), bpy.types.EnumProperty)
    scene.tool_settings.snap_elements_base = {"VERTEX", "EDGE"}
    assert snap_flags.read(scene.tool_settings) == ("EDGE", "VERTEX")


def test_snapshot_refines_light_subtype_resizes_collections_and_projects_locks(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Snapshot.apply` handles `Light.type` refinement, resizes `ColorRamp`, `CurveMapping`, and runtime `CollectionProperty`, and `projected` honors locks."""
    light = bpy.data.lights.new("ProbeLight", type="POINT")
    settled(assigned(light, {("type",): "SPOT", ("spot_size",): 0.75, ("energy",): 42.0}))
    spot = bpy.data.lights["ProbeLight"]
    assert isinstance(spot, bpy.types.SpotLight)
    assert (spot.spot_size, spot.energy) == pytest.approx((0.75, 42.0), rel=1e-5)

    captured_spot = settled(Snapshot.capture(spot))
    assert settled(Snapshot.parsed("spot", captured_spot.text)) == captured_spot

    light_other = bpy.data.lights.new("OtherLight", type="POINT")
    assert isinstance(light_other, bpy.types.PointLight)
    light_other.energy = 10.0
    current_other = settled(Snapshot.capture(light_other))
    refused(captured_spot.projected(light_other, current_other), Reason.OUTSIDE)

    other_spot = bpy.data.lights.new("OtherSpot", type="SPOT")
    assert isinstance(other_spot, bpy.types.SpotLight)
    other_spot.energy = 5.0
    other_spot.spot_size = 1.2
    cur_spot = settled(Snapshot.capture(other_spot))
    sparse, _ = settled(captured_spot.projected(other_spot, cur_spot, locked=frozenset({("energy",)})))
    settled(sparse.apply(other_spot).outcome)
    assert (other_spot.energy, other_spot.spot_size) == pytest.approx((5.0, 0.75), rel=1e-5)

    mat = bpy.data.materials.new("RampMat")
    assert mat.node_tree is not None
    ramp_node = mat.node_tree.nodes.new("ShaderNodeValToRGB")
    assert isinstance(ramp_node, bpy.types.ShaderNodeValToRGB)
    ramp = ramp_node.color_ramp
    assert ramp is not None
    ramp.elements.new(0.5)
    ramp.elements[1].color = (0.2, 0.4, 0.6, 1.0)
    three_stop = settled(Snapshot.capture(ramp))
    ramp.elements.remove(ramp.elements[1])
    settled(three_stop.apply(ramp).outcome)
    assert len(ramp.elements) == 3
    assert tuple(ramp.elements[1].color) == pytest.approx((0.2, 0.4, 0.6, 1.0), abs=1e-5)

    curve_map = scene.view_settings.curve_mapping
    assert curve_map is not None
    curve = curve_map.curves[0]
    curve.points.new(0.4, 0.7)
    three_pt = settled(Snapshot.capture(curve_map))
    curve.points.remove(curve.points[1])
    settled(three_pt.apply(curve_map).outcome)
    assert len(curve.points) == 3
    assert curve.points[1].location.to_tuple() == pytest.approx((0.4, 0.7), abs=1e-5)

    attachment = Attachment(key="rows_probe", form=_RuntimeSettings, owner=bpy.types.Scene)
    active = registered((attachment,))
    settings = settled(attachment.read(active, scene))
    r0, r1 = settings.rows.add(), settings.rows.add()
    r0.label, r0.value = "alpha", 11
    r1.label, r1.value = "beta", 22
    two_rows = settled(Snapshot.capture(settings, owned=active.owns))
    settings.rows.clear()
    settled(two_rows.apply(settings).outcome)
    assert [(row.label, row.value) for row in settings.rows] == [("alpha", 11), ("beta", 22)]

    refused(Snapshot.parsed("corrupt", "{not-json"), Reason.UNREADABLE)
    other_spot.energy = 1.0
    settled(captured_spot.apply(other_spot).outcome)
    assert other_spot.energy == pytest.approx(42.0, rel=1e-5)
    refused(captured_spot.apply(scene).outcome, Reason.OUTSIDE)


def test_recovery_three_way_revert_preserves_user_edits_after_reload(identity: Identity, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """`Recovery` reverts untouched values, preserves post-apply user edits, and restores all `before` values when `after=None`."""
    recovery = Recovery.before_after(identity.manifest.id, "snap_recovery")
    scene.frame_start, scene.frame_end = 10, 100
    target = Snapshot.of(bpy.types.Scene, {("frame_start",): 20, ("frame_end",): 200})

    settled(recovery.recorded(scene, ((scene, target),), lambda ends: ends))
    assert (scene.frame_start, scene.frame_end) == (20, 200)

    scene.frame_end = 333
    scene = blend_file.reload()
    assert settled(recovery.reverted(scene)) is True
    assert (scene.frame_start, scene.frame_end) == (10, 333)
    assert settled(recovery.reverted(scene)) is False

    settled(recovery.recorded(scene, ((scene, target),), lambda ends: ends))
    stored_pair = settled(recovery.stored.read(scene))
    assert stored_pair.is_some()
    crash_only = BeforeAfter(before=stored_pair.value.before)
    settled(recovery.stored.write(scene, crash_only))
    scene.frame_start, scene.frame_end = 44, 444
    assert settled(recovery.reverted(scene)) is True
    assert (scene.frame_start, scene.frame_end) == (10, 333)
