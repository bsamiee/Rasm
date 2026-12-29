"""Share one folder of renders between open Blenders, and keep what Blender rendered apart."""

from collections.abc import Callable
import datetime
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.settings.preferences import PreferencesPage
from rasm.blender_host.addons import Registered
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.rasters.files.images import emitted, Subimage
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.frames import CompletedRender, RenderOrigin
from rasm.render.capture.slots import holds_picture
from rasm.review.history import HISTORY, RenderHistory
from rasm.review.stored_renders import RenderFiles, StoredRender, StoredRenders
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _render(minute: int, camera: str = "Front", blend_file: str = "/jobs/kiosk.blend", scene: str = "Kiosk") -> StoredRender:
    key = content_hash(StoredRender, minute, camera, blend_file)
    origin = RenderOrigin(blend_file=blend_file, scene_name=scene, camera_name=camera, engine="CYCLES", sample=SceneFrame(1))
    return StoredRender(key=key, picture=key, space="Linear Rec.709", raw=None, size=(8, 4), moment=datetime.datetime(2026, 5, 1, 12, minute, tzinfo=datetime.UTC), session="", origin=origin)


def _filled(files: RenderFiles) -> Outcome[int]:
    return Ok(files.frame.write_bytes(b"pixels"))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def opened(registered: Registered, tmp_path: Path) -> Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]]:
    """Open the case's folder as one more session, with what it hears is gone."""
    log = registered(()).log

    def session() -> tuple[StoredRenders, list[frozenset[ContentHash]]]:
        gone: list[frozenset[ContentHash]] = []
        return StoredRenders(folder=tmp_path / "history", log=log, changed=gone.append, interval=0.0, patience=datetime.timedelta()), gone

    return session


@pytest.fixture
def history(registered: Registered) -> RenderHistory:
    """Register a history, and empty its folder, which every case of one Blender shares."""
    held = HISTORY[registered((PreferencesPage(), HISTORY))]
    settled(held.stored.clear())
    return held


# --- [TESTS] ----------------------------------------------------------------------------


def test_two_sessions_keep_each_others_renders_notes_and_removals(opened: Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]]) -> None:
    """Store from both sessions, note in one, store the same picture again and remove in the other. A note written while the picture is stored again is refused, not lost."""
    (ours, _), (theirs, heard) = opened(), opened()
    first, second = _render(1), _render(2)
    settled(ours.add(first, _filled))
    settled(theirs.add(second, _filled))
    assert ours.renders == theirs.renders == (second, first)

    noted = settled(ours.annotate(first.key, "client pick"))
    assert theirs.get(first.key) == Some(noted)

    def noted_meanwhile(files: RenderFiles) -> Outcome[int]:
        refused(ours.annotate(first.key, "never kept"), Reason.LOCKED)
        return _filled(files)

    assert settled(theirs.add(first, noted_meanwhile)).note == "client pick"

    settled(ours.remove((first.key,)))
    assert theirs.renders == (second,)
    assert heard[-1] == {first.key}
    refused(theirs.annotate(first.key, "too late"), Reason.ABSENT)
    assert theirs.renders == (second,)


@pytest.mark.parametrize("own_scenes", [False, True], ids=["cameras of one scene", "a scene for each camera"])
def test_render_before_is_of_the_same_camera_and_outlives_the_limit(opened: Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]], *, own_scenes: bool) -> None:
    """Render twelve cameras twice under a limit of ten, beside another project with a scene and camera of the same names."""
    renders, _ = opened()
    elsewhere, picked = _render(0, "Camera 1", "/jobs/other.blend"), _render(1, "Camera 1", "/jobs/other.blend")
    cameras = tuple(f"Camera {number}" for number in range(12))
    takes = tuple(tuple(_render(2 + 12 * take + index, camera, scene=camera if own_scenes else "Kiosk") for index, camera in enumerate(cameras)) for take in range(2))
    for render in (elsewhere, picked, *takes[0], *takes[1]):
        settled(renders.add(render, _filled))
    settled(renders.annotate(picked.key, "approved"))

    settled(renders.trim(10, (), takes[1][-1].origin.blend_file))

    assert {render.key for render in renders.renders} == {render.key for render in (picked, *takes[0], *takes[1])}
    assert [renders.before(render) for render in takes[1]] == list(map(Some, takes[0]))
    assert renders.before(takes[0][1]) == NOTHING
    assert {held for render in takes[1] for held in renders.latest("", render.origin).values()} == set(takes[1])


def test_render_history_deduplicates_identical_renders_and_isolates_selected(history: RenderHistory, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Reuse identical render bytes while distinguishing stable metadata and changed pixels."""
    linear = ocio_config.getCanonicalName(PyOpenColorIO.ROLE_SCENE_LINEAR)
    settings, start = Snapshot.of(bpy.types.Scene, {"frame_current": 1}), datetime.datetime(2026, 5, 1, 12, 0, tzinfo=datetime.UTC)

    def record(seconds: int, shade: float, frame: int) -> None:
        rgba = numpy.full((4, 4, 4), (shade, shade, shade, 1.0), dtype=numpy.float32)
        spec = OpenImageIO.ImageSpec(4, 4, 4, OpenImageIO.FLOAT)
        spec.channelnames = tuple(f"ViewLayer.Combined.{channel}" for channel in "RGBA")
        path = settled(emitted(tmp_path / f"{seconds}.exr", (Subimage(spec=spec, pixels=lambda: Ok(rgba)),)))
        rendered = CompletedRender.stored(settled(Multilayer.read(path)), ocio_config, space=linear, origin=RenderOrigin(sample=SceneFrame(frame)))
        settled(history.store(settings, start + datetime.timedelta(seconds=seconds), rendered))

    record(0, 0.4, 1)
    (original,) = history.stored.renders
    record(5, 0.4, 1)
    (deduplicated,) = history.stored.renders
    assert deduplicated.key == original.key

    record(10, 0.8, 1)
    record(15, 0.8, 2)
    newest, changed_pixels, earliest = history.stored.renders
    assert earliest.key == original.key
    assert len({render.key for render in (newest, changed_pixels, earliest)}) == 3
    for render, shade in ((newest, 0.8), (changed_pixels, 0.8), (earliest, 0.4)):
        image = settled(settled(history.completed(render)).read())
        numpy.testing.assert_allclose(image.pixels, numpy.full((4, 4, 4), (shade, shade, shade, 1.0), dtype=numpy.float32), atol=1e-6)

    assert history.key(bpy.data.images.new("PlainImage", width=2, height=2)) == NOTHING
    refused(history.selected(bpy.context), Reason.ABSENT)


def test_history_keeps_each_render_blender_started(history: RenderHistory, camera_scene: bpy.types.Scene) -> None:
    """Store two native renders finished moments apart, and match each slot to its own."""
    scene, camera = camera_scene, camera_scene.camera
    assert camera is not None
    camera.location.z = 4.0
    panel, _ = emission_plane(scene, size=8.0, name="Panel")
    material = panel.active_material
    assert material is not None
    settled(write(scene, {"render_keep_previous": 1, "display.shading.light": "FLAT", "display.shading.color_type": "MATERIAL"}))
    settled(write(scene.render, {"engine": "BLENDER_WORKBENCH", "resolution_x": 12, "resolution_y": 8, "resolution_percentage": 100}))

    for shade in (0.2, 0.6):
        material.diffuse_color = (shade, shade, shade, 1.0)
        assert bpy.ops.render.render() == {"FINISHED"}

    later, earlier = history.stored.renders
    assert history.stored.before(later) == Some(earlier)
    assert history.latest(scene) == Some(later)
    image = scene.render_image
    assert image is not None
    last, previous = (slot for slot in image.render_slots if slot.has_result and not slot.is_animation)
    assert [[settled(holds_picture(scene, slot, render.picture)) for render in (later, earlier)] for slot in (last, previous)] == [[True, False], [False, True]]
