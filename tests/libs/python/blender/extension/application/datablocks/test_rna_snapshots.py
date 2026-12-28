"""Members written by data path, what a scope puts back, snapshots, and edits several tools take back."""

from collections.abc import Callable
from contextlib import ExitStack
from itertools import permutations
from pathlib import Path
from typing import Annotated

import bpy
from expression import Some
import pytest

from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.animation.curves import animate, Animation, Driver, Keyframes
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, path_from_id, PropertyCollection
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _Row(bpy.types.PropertyGroup):
    """Item of a collection an extension registers."""

    label: Annotated[str, bpy.props.StringProperty(default="")]
    value: Annotated[int, bpy.props.IntProperty(default=0)]


class _Settings(bpy.types.PropertyGroup):
    """Settings an extension registers on a scene."""

    rows: Annotated[PropertyCollection[_Row], bpy.props.CollectionProperty(type=_Row)]


# --- [TESTS] ----------------------------------------------------------------------------

# --- [WRITES]


def test_structs_blender_names_no_path_for_are_reached_from_their_holder(scene: bpy.types.Scene) -> None:
    """Blender builds no path for a curve mapping or for stereo settings."""
    curves, stereo = scene.view_settings.curve_mapping, scene.render.image_settings.stereo_3d_format
    assert curves is not None
    assert [path_from_id(struct) for struct in (scene, curves, stereo)] == [Some(""), Some("view_settings.curve_mapping"), Some("render.image_settings.stereo_3d_format")]


def test_members_that_hold_each_other_back_are_written_in_any_order(scene: bpy.types.Scene) -> None:
    """Only a multilayer file takes its own format, no PNG holds 32 bits, and each handle of a strip stops at the other one. A closed scope puts them all back."""
    strip = scene.sequence_editor_create().strips.new_effect(name="Card", type="COLOR", channel=1, frame_start=1, length=10)
    cases: tuple[tuple[BpyStruct, dict[str, Value]], ...] = (
        (scene.render.image_settings, {"media_type": "MULTI_LAYER_IMAGE", "file_format": "OPEN_EXR_MULTILAYER", "color_depth": "32"}),
        (strip, {"left_handle": 40, "right_handle": 50}),
        (strip, {"left_handle": -30, "right_handle": -20}),
    )
    for owner, values in cases:
        before = {path: owner.path_resolve(path) for path in values}
        for order in permutations(values.items()):
            with ExitStack() as scope:
                assert settled(write(owner, dict(order), scope=scope)) == before
                assert {path: owner.path_resolve(path) for path in values} == values
            assert {path: owner.path_resolve(path) for path in values} == before


def test_a_value_blender_would_cut_or_clamp_is_refused(scene: bpy.types.Scene) -> None:
    """A name holds 255 bytes of UTF-8, and a gamma starts at 0. A number that was rounded to single precision as it was stored is no change."""
    for name in ("é" * 128, "Shot\x001"):
        refused(write(scene, {"name": name}), Reason.OUTSIDE)
    refused(write(scene, {"view_settings.gamma": -1.0}), Reason.OUTSIDE)

    longest = f"{'é' * 127}e"
    settled(write(scene, {"name": longest, "view_settings.gamma": 1.2}))
    assert scene.name == longest
    assert settled(write(scene, {"name": longest, "view_settings.gamma": 1.2})) == {}


def test_write_takes_a_custom_property_in_the_type_it_has() -> None:
    """A rig's control keeps its type when a whole number arrives, as a driver on it would read another one, and the scope gives back values, bytes and pointers."""
    rig, goal = bpy.data.objects.new("Rig", None), bpy.data.objects.new("Goal", None)
    rig["ik.blend"], rig["reach"], rig["seal"], rig["target"] = 0.25, [1.0, 2.0], b"\x00\xff", goal
    with ExitStack() as scope:
        changed = settled(write(rig, {'["ik.blend"]': 1, '["reach"]': (3.0, 4.0), '["seal"]': b"\x01", '["target"]': IdName(name="Rig")}, scope=scope))
        assert changed == {'["ik.blend"]': 0.25, '["reach"]': (1.0, 2.0), '["seal"]': "AP8=", '["target"]': goal}
        assert (type(rig["ik.blend"]), rig["ik.blend"], rig["reach"].to_list(), rig["seal"], rig["target"]) == (float, 1.0, [3.0, 4.0], b"\x01", rig)
    assert (rig["ik.blend"], rig["reach"].to_list(), rig["seal"], rig["target"]) == (0.25, [1.0, 2.0], b"\x00\xff", goal)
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


# --- [SNAPSHOTS]


def test_a_snapshot_goes_to_another_data_block_of_its_type_but_for_what_is_locked() -> None:
    """A light takes the size of its cone as it becomes a spot. Its values travel as text to another spot, and a point light or other text refuses them."""
    settled(write(bpy.data.lights.new("Key", "POINT"), {"spot_size": 0.75, "type": "SPOT", "energy": 42.0}))
    other, point = bpy.data.lights.new("Fill", "SPOT"), bpy.data.lights.new("Bulb", "POINT")
    settled(write(other, {"energy": 5.0}))
    saved = settled(Snapshot.parsed("clipboard", settled(Snapshot.capture(bpy.data.lights["Key"])).text))

    free, after = settled(saved.projected(other, settled(Snapshot.capture(other)), locked=frozenset({"energy"})))
    settled(free.apply(other).outcome)
    assert settled(Snapshot.capture(other)) == after
    assert (after.values["energy"], after.values["spot_size"]) == (5.0, 0.75)
    refused(saved.apply(point).outcome, Reason.OUTSIDE)
    refused(Snapshot.parsed("clipboard", "{not-json"), Reason.UNREADABLE)


def test_a_snapshot_leaves_alone_how_many_renders_the_session_keeps(scene: bpy.types.Scene) -> None:
    """A lower number deletes the renders above it, so the settings of an older render come back without it."""
    settled(write(scene, {"render_keep_previous": 1, "render.resolution_x": 640}))
    held = settled(Snapshot.capture(scene))
    settled(write(scene, {"render_keep_previous": 3, "render.resolution_x": 320}))
    settled(held.apply(scene).outcome)
    assert (scene.path_resolve("render_keep_previous"), scene.render.resolution_x) == (3, 640)


def test_a_snapshot_brings_back_the_rows_of_an_extension_and_starts_none(registered: Registered, scene: bpy.types.Scene) -> None:
    """Blender stores a group in the file at its first read, so a scene is read around the groups no one has used."""
    attachment = Attachment(key="rows_probe", form=_Settings, owner=bpy.types.Scene)
    active = registered((attachment,))
    name = active.identifier(attachment.key)
    assert name not in {descriptor.path for descriptor in Descriptor.saved(scene, owned=active.owns)}
    assert not scene.is_property_set(name, ghost=False)

    settings = settled(attachment.read(active, scene))
    for label, value in (("alpha", 11), ("beta", 22)):
        row = settings.rows.add()
        row.label, row.value = label, value
    held = settled(Snapshot.capture(settings, owned=active.owns))
    settings.rows.clear()
    settled(held.apply(settings).outcome)
    assert [(row.label, row.value) for row in settings.rows] == [("alpha", 11), ("beta", 22)]


# --- [EDITS]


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
    settled(
        animate((
            (item, Animation(path="location[2]", source=Keyframes(frames=(1.0, 11.0), values=(0.0, 10.0)))),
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
    assert (item.location.to_tuple(), item.hide_render) == ((7.0, 0.0, 10.0), True)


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
    assert (override.location.to_tuple(), override.scale.to_tuple()) == ((4.0, 0.0, 0.0), (2.0, 2.0, 2.0))


def test_a_refused_edit_changes_nothing_and_a_value_that_no_longer_fits_is_named(scene: bpy.types.Scene) -> None:
    """A person gives an EXR a depth PNG cannot store and removes a view layer the edit wrote to. An edit whose holder was removed comes off with the next one."""
    edit, image, layer = RevertibleEdit.of("studio", "format"), scene.render.image_settings, scene.view_layers.new("Gone")
    refused(edit.apply(scene, ((scene, Snapshot.of(bpy.types.Scene, {"frame_start": 5, "render.engine": "ABSENT"})),)), BlenderReason.REFUSED)
    assert (scene.frame_start, settled(edit.pending(scene)), len(bpy.data.collections)) == (1, False, 0)

    settled(edit.apply(scene, ((scene, Snapshot.of(bpy.types.Scene, {"render.image_settings.file_format": "OPEN_EXR", 'view_layers["Gone"].samples': 8})),)))
    image.color_depth = "32"
    scene.view_layers.remove(layer)
    other = bpy.data.scenes.new("Other")
    settled(edit.apply(other, ((scene, Snapshot.of(bpy.types.Scene, {"frame_start": 7})),)))
    bpy.data.scenes.remove(other)

    report = settled(edit.revert(scene))
    assert report is not None
    assert sorted(report.skipped) == [f"{scene!r}.render.image_settings.color_depth", f'{scene!r}.view_layers["Gone"].samples']
    assert (image.file_format, scene.frame_start) == ("PNG", 1)
