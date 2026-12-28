"""Data paths of structs, writes in the order Blender needs, what a scope puts back, `Snapshot` capture and projection, and edits undone from a receipt."""

from collections.abc import Mapping
from contextlib import ExitStack
from itertools import starmap
from pathlib import Path
from typing import Annotated

import bpy
from expression import Some
from mathutils import Vector
import msgspec
import numpy
import pytest

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import storable_floats, storable_text
from rasm.datablocks.rna.structs import path_from_id, PropertyCollection
from rasm.datablocks.rna.values import is_stored, Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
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
    assert path_from_id(scene) == Some("")
    assert scene.view_settings.curve_mapping is not None
    assert path_from_id(scene.view_settings.curve_mapping) == Some("view_settings.curve_mapping")
    assert path_from_id(scene.render.image_settings.stereo_3d_format) == Some("render.image_settings.stereo_3d_format")


def test_descriptor_leading_order_gated_governors_and_no_ghost_idprops(registered: Registered, scene: bpy.types.Scene) -> None:
    """`write` sets members that reset others first, `GATED` hides override-only members until active, and `Descriptor.saved` creates zero ghost IDProps."""
    img = scene.render.image_settings
    img.color_management = "FOLLOW_SCENE"
    assert not any(desc.prop.identifier == "linear_colorspace_settings" for desc in Descriptor.saved(img))
    assert any(desc.prop.identifier == "linear_colorspace_settings" for desc in Descriptor.saved(img, inactive=True))

    settled(write(img, {"color_depth": "32", "file_format": "OPEN_EXR", "media_type": "IMAGE", "color_management": "OVERRIDE"}))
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
    gamma = Descriptor.of(bpy.types.ColorManagedViewSettings, "gamma", bpy.types.FloatProperty)
    val = float(numpy.float32(1.2345679))
    assert gamma.equal(val, 1.2345679012345678)
    assert not gamma.equal(val, 1.2345)
    refused(storable_floats(gamma.prop, -10.0), Reason.OUTSIDE)

    name_prop = Descriptor.of(bpy.types.ID, "name", bpy.types.StringProperty).prop
    assert name_prop.length_max > 0
    refused(storable_text(name_prop, "bad\x00name"), Reason.OUTSIDE)
    too_long_utf8 = "\u00e9" * (name_prop.length_max // 2 + 1)
    refused(storable_text(name_prop, too_long_utf8), Reason.OUTSIDE)
    exact_fit = "a" * (name_prop.length_max - 1)
    assert settled(storable_text(name_prop, exact_fit)) == exact_fit

    assert settled(write(scene, {"frame_start": 5})) == {"frame_start": 1}
    assert settled(write(scene, {"frame_start": 5})) == {}

    snap_flags = Descriptor.of(bpy.types.ToolSettings, "snap_elements_base", bpy.types.EnumProperty)
    scene.tool_settings.snap_elements_base = {"VERTEX", "EDGE"}
    assert snap_flags.read(scene.tool_settings) == ("EDGE", "VERTEX")


def test_snapshot_refines_light_subtype_resizes_collections_and_projects_locks(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Snapshot.apply` handles `Light.type` refinement, resizes `ColorRamp`, `CurveMapping`, and runtime `CollectionProperty`, and `projected` honors locks."""
    light = bpy.data.lights.new("ProbeLight", type="POINT")
    settled(write(light, {"type": "SPOT", "spot_size": 0.75, "energy": 42.0}))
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
    sparse, _ = settled(captured_spot.projected(other_spot, cur_spot, locked=frozenset({"energy"})))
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


@pytest.mark.parametrize("handles", [(40, 50), (-30, -20)], ids=["later", "earlier"])
def test_write_moves_both_handles_of_a_strip_past_where_they_were(scene: bpy.types.Scene, handles: tuple[int, int]) -> None:
    """Blender stops each handle of a strip at the other one, so the first handle written is short of its frame until the second has moved."""
    strip = scene.sequence_editor_create().strips.new_effect(name="Card", type="COLOR", channel=1, frame_start=1, length=10)
    assert (strip.left_handle, strip.right_handle) == (1, 11)

    with ExitStack() as scope:
        settled(write(strip, dict(zip(("left_handle", "right_handle"), handles, strict=True)), scope=scope))
        assert (strip.left_handle, strip.right_handle) == handles
    assert (strip.left_handle, strip.right_handle) == (1, 11)


def test_scope_puts_back_what_a_setting_reset_as_it_changed(scene: bpy.types.Scene) -> None:
    """A display without the view and a video format reset members in two other groups, which return with the settings themselves."""
    view, image, video = scene.view_settings, scene.render.image_settings, scene.render.ffmpeg
    view.view_transform, image.color_depth = "Filmic", "16"

    def held() -> tuple[object, ...]:
        return scene.display_settings.display_device, view.view_transform, view.look, image.media_type, image.file_format, image.color_depth, video.format, video.codec, video.video_bitrate

    before = held()
    with ExitStack() as scope:
        settled(write(scene, {"display_settings.display_device": "Rec.2100-PQ", "render.image_settings.media_type": "VIDEO"}, scope=scope))
        assert view.view_transform != "Filmic"
        assert image.file_format == "FFMPEG"
    assert held() == before


def test_undo_reads_its_receipt_after_a_reload_and_keeps_what_changed_since(addon: Addon, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """A value someone changed after the edit stays, the others return, and a second undo finds nothing."""
    edit = RevertibleEdit.of(addon.manifest.id, "snap_recovery")
    scene.frame_start, scene.frame_end = 10, 100
    target = Snapshot.of(bpy.types.Scene, {"frame_start": 20, "frame_end": 200})

    settled(edit.apply(scene, ((scene, target),)))
    assert (scene.frame_start, scene.frame_end) == (20, 200)

    scene.frame_end = 333
    scene = blend_file.reload()
    report = settled(edit.revert(scene))
    assert report is not None
    assert report.kept == (f"{scene!r}.frame_end",)
    assert (scene.frame_start, scene.frame_end) == (10, 333)
    assert settled(edit.revert(scene)) is None


def test_undo_of_an_edit_that_never_finished_restores_every_value(addon: Addon, scene: bpy.types.Scene) -> None:
    """A receipt without what the edit left, as a crash leaves it, puts back whatever it finds."""
    edit = RevertibleEdit.of(addon.manifest.id, "snap_recovery")
    scene.frame_start, scene.frame_end = 10, 100
    settled(edit.apply(scene, ((scene, Snapshot.of(bpy.types.Scene, {"frame_start": 20, "frame_end": 200})),)))
    receipt = settled(edit.receipts.read(scene))
    assert receipt.is_some()
    settled(edit.receipts.write(scene, msgspec.structs.replace(receipt.value, after=None)))

    scene.frame_start, scene.frame_end = 44, 444
    settled(edit.revert(scene))
    assert (scene.frame_start, scene.frame_end) == (10, 100)


def test_undo_over_three_scenes_and_an_override_keeps_five_edits_and_names_a_lost_path(addon: Addon, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Forty settings change in one edit, the engine and file format among them. Five are changed again and a view layer is removed before the undo."""
    library = tmp_path / "shared.blend"
    source = bpy.data.objects.new("Shared", None)
    bpy.data.libraries.write(str(library), {source})
    bpy.data.objects.remove(source)
    with bpy.data.libraries.load(str(library), link=True) as (_, linked):
        linked.objects = ["Shared"]
    shared = bpy.data.objects["Shared", str(library)]
    override = shared.override_create()
    assert isinstance(override, bpy.types.Object)
    scene.collection.objects.link(override)

    second, third = bpy.data.scenes.new("Second"), bpy.data.scenes.new("Third")
    layer = second.view_layers.new("Gone")
    values: dict[str, Value] = {
        "render.engine": "CYCLES",
        "cycles.samples": 17,
        "render.resolution_x": 321,
        "render.resolution_y": 123,
        "render.resolution_percentage": 50,
        "render.fps": 30,
        "render.film_transparent": True,
        "render.image_settings.file_format": "OPEN_EXR",
        "render.image_settings.color_depth": "16",
        "frame_start": 11,
        "frame_end": 99,
        "view_settings.exposure": 1.5,
    }
    lost = f'view_layers["{layer.name}"].samples'
    placed: dict[str, Value] = {"location": (1.0, 2.0, 3.0), "hide_render": True, "empty_display_size": 2.0}
    owners = ((scene, values), (second, {**values, lost: 8}), (third, values), (override, placed))
    assert sum(len(members) for _, members in owners) == 40

    def held(owner: bpy.types.ID, members: Mapping[str, Value], /) -> dict[str, object]:
        return {path: tuple(value) if isinstance(value := owner.path_resolve(path), Vector) else value for path in members if path != lost}

    before = tuple(starmap(held, owners))
    edit = RevertibleEdit.of(addon.manifest.id, "look")
    settled(edit.apply(scene, ((owner, Snapshot.of(type(owner), members)) for owner, members in owners)))
    assert tuple(starmap(held, owners)) == tuple({path: value for path, value in members.items() if path != lost} for _, members in owners)

    scene.render.resolution_x, scene.frame_end, second.render.fps, third.view_settings.exposure, override.location = 640, 120, 25, 0.25, (9.0, 9.0, 9.0)
    later = {f"{scene!r}.render.resolution_x": 640, f"{scene!r}.frame_end": 120, f"{second!r}.render.fps": 25, f"{third!r}.view_settings.exposure": 0.25, f"{override!r}.location": (9.0, 9.0, 9.0)}
    second.view_layers.remove(layer)

    report = settled(edit.revert(scene))
    assert report is not None
    assert set(report.kept) == later.keys()
    assert report.skipped == (f"{second!r}.{lost}",)
    assert tuple(starmap(held, owners)) == tuple({path: later.get(f"{owner!r}.{path}", value) for path, value in prior.items()} for (owner, _), prior in zip(owners, before, strict=True))
    assert not settled(edit.pending(scene))
