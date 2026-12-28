"""Data paths of structs, writes in any order, what a scope puts back, `Snapshot` capture and projection, and edits several tools take back."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from itertools import starmap
from pathlib import Path
from typing import Annotated

import bpy
from expression import Some
from mathutils import Vector
import numpy
import pytest

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.animation.curves import animate, Animation, Driver, Keyframes
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import path_from_id, PropertyCollection
from rasm.datablocks.rna.values import is_stored, storable_floats, storable_text, Value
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


def test_write_takes_a_custom_property_in_the_type_it_has() -> None:
    """A rig's control keeps its type when a whole number arrives, as a driver on it would read another one, and the scope gives back the value."""
    rig = bpy.data.objects.new("Rig", None)
    rig["ik.blend"], rig["reach"] = 0.25, [1.0, 2.0]
    with ExitStack() as scope:
        assert settled(write(rig, {'["ik.blend"]': 1, '["reach"]': (3.0, 4.0)}, scope=scope)) == {'["ik.blend"]': 0.25, '["reach"]': (1.0, 2.0)}
        assert (type(rig["ik.blend"]), rig["ik.blend"], rig["reach"].to_list()) == (float, 1.0, [3.0, 4.0])
    assert (rig["ik.blend"], rig["reach"].to_list()) == (0.25, [1.0, 2.0])
    refused(write(rig, {'["missing"]': 1.0}), Reason.ABSENT)


def test_scope_puts_back_what_a_setting_reset_as_it_changed(scene: bpy.types.Scene) -> None:
    """A display without the view and a video format reset members in two other groups, which return with the settings themselves."""
    view, image, video = scene.view_settings, scene.render.image_settings, scene.render.ffmpeg
    settled(write(scene, {"view_settings.view_transform": "Filmic", "render.image_settings.color_depth": "16"}))

    def held() -> tuple[object, ...]:
        return scene.display_settings.display_device, view.view_transform, view.look, image.media_type, image.file_format, image.color_depth, video.format, video.codec, video.video_bitrate

    before = held()
    with ExitStack() as scope:
        settled(write(scene, {"display_settings.display_device": "Rec.2100-PQ", "render.image_settings.media_type": "VIDEO"}, scope=scope))
        assert view.view_transform != "Filmic"
        assert image.file_format == "FFMPEG"
    assert held() == before


def test_scope_puts_back_units_a_scene_out_of_the_window_reset(scene: bpy.types.Scene) -> None:
    """A unit system resets the units of its own scene and leaves those of the scene in the window alone, and a rotation returns as it was typed."""
    other, turned = bpy.data.scenes.new("Other"), bpy.data.objects.new("Turned", None)
    settled(write(scene, {"unit_settings.length_unit": "MILLIMETERS"}))
    settled(write(other, {"unit_settings.length_unit": "MILLIMETERS"}))
    turned.rotation_euler = (0.0, 0.0, 7.0)
    with ExitStack() as scope:
        settled(write(other, {"unit_settings.system": "IMPERIAL"}, scope=scope))
        settled(write(turned, {"rotation_mode": "QUATERNION"}, scope=scope))
        assert (scene.unit_settings.length_unit, other.unit_settings.length_unit != "MILLIMETERS") == ("MILLIMETERS", True)
    assert (other.unit_settings.system, other.unit_settings.length_unit) == ("METRIC", "MILLIMETERS")
    assert (turned.rotation_mode, tuple(turned.rotation_euler)) == ("XYZ", (0.0, 0.0, 7.0))


@pytest.mark.parametrize("order", [("solo", "sets"), ("sets", "solo")], ids=["first-in", "last-in"])
def test_edits_of_one_member_come_off_in_any_order(scene: bpy.types.Scene, blend_file: BlendFile, order: tuple[str, str]) -> None:
    """Two extensions change the same members, the second one after a person moved the frame range. The file is opened again between the edits and the first taken back."""
    camera = bpy.data.cameras.new("Lens")
    camera.lens, scene.frame_start, scene.frame_end = 35.0, 10, 100
    edits = {name: RevertibleEdit.of(name, "edit") for name in ("solo", "sets")}
    settled(edits["solo"].apply(scene, ((scene, Snapshot.of(bpy.types.Scene, {"frame_end": 200, "render.use_border": True})), (camera, Snapshot.of(bpy.types.Camera, {"lens": 50.0})))))
    scene.frame_end = 150
    settled(edits["sets"].apply(scene, ((scene, Snapshot.of(bpy.types.Scene, {"frame_end": 300, "render.use_border": True})), (camera, Snapshot.of(bpy.types.Camera, {"lens": 85.0})))))
    camera.use_fake_user = True

    scene = blend_file.reload()
    camera, (first, second) = bpy.data.cameras["Lens"], order
    assert settled(edits[first].revert(scene)) is not None
    assert (scene.frame_end, scene.render.use_border, camera.lens) == ((300, True, 85.0) if first == "solo" else (150, True, 50.0))
    settled(edits[second].revert(scene))
    assert (scene.frame_start, scene.frame_end, scene.render.use_border, camera.lens) == (10, 150, False, 35.0)
    assert settled(edits[second].revert(scene)) is None
    assert not any(collection.name.startswith(".") for collection in bpy.data.collections)


def test_an_edit_of_animated_members_leaves_them_to_their_curves(scene: bpy.types.Scene) -> None:
    """The frame moves after the edit, so the live values are neither the edit's nor a person's. One axis of the location is keyed, one was moved by hand."""
    item = bpy.data.objects.new("Keyed", None)
    scene.collection.objects.link(item)
    frames = (1.0, 11.0)
    settled(
        animate((
            (item, Animation(path="location[2]", source=Keyframes(frames=frames, values=(0.0, 10.0)))),
            (item, Animation(path="hide_render", source=Driver(values={"type": "SCRIPTED", "expression": "frame > 5"}))),
        ))
    )
    scene.frame_set(1)
    edit = RevertibleEdit.of("studio", "pose")
    settled(edit.apply(scene, ((item, Snapshot.of(bpy.types.Object, {"location": (3.0, 3.0, 3.0), "hide_render": True})),)))
    item.location.x = 7.0
    scene.frame_set(11)

    report = settled(edit.revert(scene))
    bpy.context.evaluated_depsgraph_get()
    assert report is not None
    assert report.kept == (f"{item!r}.location",)
    assert (tuple(item.location), item.hide_render) == ((7.0, 0.0, 10.0), True)

    settled(edit.apply(scene, ((item, Snapshot.of(bpy.types.Object, {"location": (3.0, 3.0, 3.0), "hide_render": False})),)))
    settled(edit.revert(scene))
    bpy.context.evaluated_depsgraph_get()
    assert (tuple(item.location), item.hide_render) == ((7.0, 0.0, 10.0), True)


def test_an_override_holds_its_edit_through_a_library_reload_and_returns_to_the_library(scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """Blender builds an override again without what the library lacks. A value it had from the library is the one the library has by then, and one of its own is its own."""
    hero = bpy.data.objects.new("Hero", None)
    hero.location = (1.0, 0.0, 0.0)
    scene.collection.objects.link(hero)
    path = detached_library()
    assert bpy.ops.wm.link(directory=f"{path}/Object/", filename="Hero") == {"FINISHED"}
    linked, shot = bpy.data.objects["Hero", str(path)], bpy.context.scene
    assert shot is not None
    assert linked.library is not None
    override = linked.override_create()
    assert isinstance(override, bpy.types.Object)
    shot.collection.objects.link(override)
    override.scale = (2.0, 2.0, 2.0)
    edit = RevertibleEdit.of("studio", "pose")
    settled(edit.apply(override, ((override, Snapshot.of(bpy.types.Object, {"location": (5.0, 5.0, 5.0), "scale": (3.0, 3.0, 3.0)})),)))

    linked.library.reload()

    override = next(item for item in bpy.data.objects if item.override_library is not None)
    assert override.override_library is not None
    reference = override.override_library.reference
    assert isinstance(reference, bpy.types.Object)
    reference.location = (4.0, 0.0, 0.0)
    settled(edit.revert(override))
    assert (tuple(override.location), tuple(override.scale)) == ((4.0, 0.0, 0.0), (2.0, 2.0, 2.0))


def test_a_refused_edit_changes_nothing_and_a_value_that_no_longer_fits_is_named(scene: bpy.types.Scene) -> None:
    """A person gives an EXR a depth PNG cannot store. An edit whose holder was removed comes off with the next one."""
    edit, image = RevertibleEdit.of("studio", "format"), scene.render.image_settings
    refused(edit.apply(scene, ((scene, Snapshot.of(bpy.types.Scene, {"frame_start": 5, "render.engine": "ABSENT"})),)), BlenderReason.REFUSED)
    assert (scene.frame_start, settled(edit.pending(scene)), len(bpy.data.collections)) == (1, False, 0)

    settled(edit.apply(scene, ((scene, Snapshot.of(bpy.types.Scene, {"render.image_settings.file_format": "OPEN_EXR"})),)))
    image.color_depth = "32"
    other = bpy.data.scenes.new("Other")
    settled(edit.apply(other, ((scene, Snapshot.of(bpy.types.Scene, {"frame_start": 7})),)))
    bpy.data.scenes.remove(other)

    report = settled(edit.revert(scene))
    assert report is not None
    assert report.skipped == (f"{scene!r}.render.image_settings.color_depth",)
    assert (image.file_format, scene.frame_start) == ("PNG", 1)


def test_an_edit_over_three_scenes_keeps_five_changes_and_names_a_lost_path(addon: Addon, scene: bpy.types.Scene) -> None:
    """Forty settings change in one edit, the engine and file format among them. Five are changed again and a view layer is removed before the edit comes off."""
    item = bpy.data.objects.new("Shared", None)
    scene.collection.objects.link(item)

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
    owners = ((scene, values), (second, {**values, lost: 8}), (third, values), (item, placed))
    assert sum(len(members) for _, members in owners) == 40

    def held(owner: bpy.types.ID, members: Mapping[str, Value], /) -> dict[str, object]:
        return {path: value.to_tuple() if isinstance(value := owner.path_resolve(path), Vector) else value for path in members if path != lost}

    before = tuple(starmap(held, owners))
    edit = RevertibleEdit.of(addon.manifest.id, "look")
    settled(edit.apply(scene, ((owner, Snapshot.of(type(owner), members)) for owner, members in owners)))
    assert tuple(starmap(held, owners)) == tuple({path: value for path, value in members.items() if path != lost} for _, members in owners)

    scene.render.resolution_x, scene.frame_end, second.render.fps, third.view_settings.exposure, item.location = 640, 120, 25, 0.25, (9.0, 9.0, 9.0)
    later = {f"{scene!r}.render.resolution_x": 640, f"{scene!r}.frame_end": 120, f"{second!r}.render.fps": 25, f"{third!r}.view_settings.exposure": 0.25, f"{item!r}.location": (9.0, 9.0, 9.0)}
    second.view_layers.remove(layer)

    report = settled(edit.revert(scene))
    assert report is not None
    assert set(report.kept) == later.keys()
    assert report.skipped == (f"{second!r}.{lost}",)
    assert tuple(starmap(held, owners)) == tuple({path: later.get(f"{owner!r}.{path}", value) for path, value in prior.items()} for (owner, _), prior in zip(owners, before, strict=True))
    assert not settled(edit.pending(scene))
