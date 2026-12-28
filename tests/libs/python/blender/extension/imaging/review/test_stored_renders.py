"""Share one folder of renders between open Blenders."""

from collections.abc import Callable
import datetime
from pathlib import Path

from expression import NOTHING, Ok, Some
import pytest

from rasm.blender_host.addons import Registered
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.records.faults import Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.review.stored_renders import RenderFiles, RenderOrigin, StoredRender, StoredRenders
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _render(minute: int, camera: str = "Front", blend_file: str = "/jobs/kiosk.blend") -> StoredRender:
    key = content_hash(StoredRender, minute, camera, blend_file)
    origin = RenderOrigin(moment=datetime.datetime(2026, 5, 1, 12, minute, tzinfo=datetime.UTC), session="", blend_file=blend_file, scene_name="Kiosk", camera_name=camera, engine="CYCLES")
    return StoredRender(key=key, picture=key, space="Linear Rec.709", raw=None, sample=SceneFrame(1), size=(8, 4), origin=origin)


def _filled(files: RenderFiles) -> Outcome[int]:
    return Ok(files.frame.write_bytes(b"pixels"))


@pytest.fixture
def opened(registered: Registered, tmp_path: Path) -> Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]]:
    """Open the case's folder as one more session, with what it hears is gone."""
    log = registered(()).log

    def session() -> tuple[StoredRenders, list[frozenset[ContentHash]]]:
        gone: list[frozenset[ContentHash]] = []
        return StoredRenders(folder=tmp_path / "history", log=log, changed=gone.append, interval=0.0, patience=datetime.timedelta()), gone

    return session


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
    assert settled(theirs.add(first, _filled)).note == "client pick"

    def noted_meanwhile(files: RenderFiles) -> Outcome[int]:
        refused(ours.annotate(first.key, "never kept"), Reason.LOCKED)
        return _filled(files)

    assert settled(theirs.add(first, noted_meanwhile)).note == "client pick"

    settled(ours.remove((first.key,)))
    assert theirs.renders == (second,)
    assert heard[-1] == {first.key}
    refused(theirs.annotate(first.key, "too late"), Reason.ABSENT)
    assert theirs.renders == (second,)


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


def test_clearing_the_history_frees_files_no_render_lists(opened: Callable[[], tuple[StoredRenders, list[frozenset[ContentHash]]]]) -> None:
    """Remove a file left behind beside the renders, and store again afterwards."""
    renders, _ = opened()
    settled(renders.add(_render(1), _filled))
    renders.folder.joinpath("left.exr").write_bytes(bytes(1000))
    assert settled(renders.clear()) > 1000
    assert renders.renders == ()
    assert settled(renders.add(_render(2), _filled)).origin.camera_name == "Front"
