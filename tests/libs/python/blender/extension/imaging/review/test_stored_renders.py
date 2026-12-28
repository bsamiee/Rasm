"""Share one folder of renders between open Blenders, and find a render again from the slot it is in."""

from collections.abc import Callable
import datetime
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
import PyOpenColorIO
import pytest

from rasm.addons.settings.preferences import PreferencesPage
from rasm.blender_host.addons import Registered
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.frames import picture_hash
from rasm.render.capture.slots import holds_picture, slots_of
from rasm.review.history import HISTORY
from rasm.review.stored_renders import RenderFiles, RenderOrigin, StoredRender, StoredRenders
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _render(minute: int, camera: str = "Front", blend_file: str = "/jobs/kiosk.blend") -> StoredRender:
    key = content_hash(StoredRender, minute, camera, blend_file)
    origin = RenderOrigin(moment=datetime.datetime(2026, 5, 1, 12, minute, tzinfo=datetime.UTC), session="", blend_file=blend_file, scene_name="Kiosk", camera_name=camera, engine="CYCLES")
    return StoredRender(key=key, picture=key, space="Linear Rec.709", raw=None, sample=SceneFrame(1), size=(8, 4), origin=origin)


def _filled(files: RenderFiles) -> Outcome[int]:
    return Ok(files.frame.write_bytes(b"pixels"))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def opened(registered: Registered, tmp_path: Path) -> Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]]:
    """Open the case's folder as one more session, with what it hears is gone."""
    log = registered(()).log

    def session() -> tuple[StoredRenders, list[frozenset[ContentHash]]]:
        gone: list[frozenset[ContentHash]] = []
        return StoredRenders(folder=tmp_path / "history", log=log, changed=gone.append, interval=0.0), gone

    return session


# --- [TESTS] ----------------------------------------------------------------------------


def test_two_sessions_keep_each_others_renders_notes_and_removals(opened: Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]]) -> None:
    """Store from both sessions, note in one, store the same picture again and remove in the other, then clear the folder with a file no render lists."""
    (ours, _), (theirs, heard) = opened(), opened()
    first, second = _render(1), _render(2)
    settled(ours.add(first, _filled))
    settled(theirs.add(second, _filled))
    assert ours.renders == theirs.renders == (second, first)

    noted = settled(ours.annotate(first.key, "client pick"))
    assert theirs.get(first.key) == Some(noted)
    assert settled(theirs.add(first, _filled)).note == "client pick"

    settled(ours.remove((first.key,)))
    assert theirs.renders == (second,)
    assert heard[-1] == {first.key}
    refused(theirs.annotate(first.key, "too late"), Reason.ABSENT)
    assert theirs.renders == (second,)

    ours.folder.joinpath("left.exr").write_bytes(bytes(1000))
    assert settled(ours.clear()) > 1000
    assert theirs.renders == ()
    settled(theirs.add(first, _filled))
    assert ours.renders == (first,)


def test_render_before_is_of_the_same_camera_and_outlives_the_limit(opened: Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]]) -> None:
    """Render twelve cameras twice under a limit of ten, beside another project with a scene and camera of the same names."""
    renders, _ = opened()
    elsewhere, picked = _render(0, "Camera 1", "/jobs/other.blend"), _render(1, "Camera 1", "/jobs/other.blend")
    cameras = tuple(f"Camera {number}" for number in range(12))
    takes = tuple(tuple(_render(2 + 12 * take + index, camera) for index, camera in enumerate(cameras)) for take in range(2))
    for render in (elsewhere, picked, *takes[0], *takes[1]):
        settled(renders.add(render, _filled))
    settled(renders.annotate(picked.key, "approved"))

    settled(renders.trim(10, takes[1][-1].origin))

    assert {render.key for render in renders.renders} == {render.key for render in (picked, *takes[0], *takes[1])}
    assert [renders.before(render) for render in takes[1]] == list(map(Some, takes[0]))
    assert renders.before(takes[0][1]) == NOTHING
    assert set(renders.latest(takes[1][0].origin)) == set(takes[1])


def test_history_keeps_each_picture_blender_rendered_once(registered: Registered, camera_scene: bpy.types.Scene, ocio_config: PyOpenColorIO.Config) -> None:
    """Render a frame twice, the next one alike and then in another color, and match each of the last two slots to its own picture."""
    history = HISTORY[registered((PreferencesPage(), HISTORY))]
    scene, camera = camera_scene, camera_scene.camera
    assert camera is not None
    camera.location.z = 4.0
    panel, _ = emission_plane(scene, size=8.0, name="Panel")
    material = panel.active_material
    assert material is not None
    settled(write(scene, {"render_keep_previous": 1, "display.shading.light": "FLAT", "display.shading.color_type": "MATERIAL", "display.render_aa": "OFF"}))
    settled(write(scene.render, {"engine": "BLENDER_WORKBENCH", "resolution_x": 12, "resolution_y": 8, "resolution_percentage": 100}))

    for frame, shade in ((1, 0.6), (1, 0.6), (2, 0.6), (2, 0.2)):
        scene.frame_set(frame)
        material.diffuse_color = (shade, shade, shade, 1.0)
        assert bpy.ops.render.render() == {"FINISHED"}

    renders = history.stored.renders
    assert [render.sample for render in renders] == [SceneFrame(2), SceneFrame(2), SceneFrame(1)]
    assert history.stored.latest(history.origin(scene)) == renders[:1]
    for render in renders:
        stored = settled(history.completed(render, ocio_config))
        assert settled(picture_hash(stored.file, stored.finished)) == render.picture
    last, previous = (slot for slot in slots_of(scene) if slot.has_result and not slot.is_animation)
    assert [[settled(holds_picture(scene, slot, render.picture)) for render in renders[:2]] for slot in (last, previous)] == [[True, False], [False, True]]
