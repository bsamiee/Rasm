"""Frame dependencies and camera selection."""

from functools import partial
from graphlib import CycleError
from itertools import combinations, pairwise

from expression import NOTHING, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm.render_jobs.queues.inventory import Frames, Job, MarkedCamera, Marker, RenderQueue
from rasm.render_jobs.workers.supervision import Machine

# --- [TESTS] ----------------------------------------------------------------------------


def test_frames_range_validation_and_step_semantics() -> None:
    """Frames refuses start > end, treats step=0 as a single frame at start, and preserves negative ranges."""
    with pytest.raises(ValueError, match="10"):
        Frames(start=10, end=5, step=1)
    with pytest.raises(msgspec.ValidationError, match=">= 0"):
        msgspec.convert({"start": 1, "end": 5, "step": -1}, Frames)
    assert list(Frames(start=7, end=20, step=0).numbers) == [7]
    assert list(Frames(start=1, end=5, step=2).numbers) == [1, 3, 5]
    assert list(Frames(start=-6, end=-2, step=2).numbers) == [-6, -4, -2]


def test_marked_camera_resolves_markers_before_first_between_and_fallback() -> None:
    """MarkedCamera picks the latest marker <= frame, falls back to the earliest marker before the first, then scene camera."""
    camera = MarkedCamera(camera="SceneCam", markers=(Marker(frame=20, camera="CamB"), Marker(frame=10, camera="CamA"), Marker(frame=30, camera="CamC")))
    assert tuple(map(camera.at, (1, 10, 19, 20, 29, 50))) == tuple(map(Some, ("CamA", "CamA", "CamA", "CamB", "CamB", "CamC")))
    assert MarkedCamera(camera="SceneCam").at(5) == Some("SceneCam")
    assert MarkedCamera().at(5) == NOTHING


def test_render_queue_refuses_out_of_range_cyclic_and_orphan_raw_prerequisites(make_job: partial[Job]) -> None:
    """RenderQueue enforces valid prerequisite indices, DAG acyclicity, and producer raw_frames for raw_source."""
    with pytest.raises(ValueError, match="1"):
        RenderQueue(jobs=(make_job(prerequisites=(1,)),), blender="5.0", extension="0.1")
    with pytest.raises(CycleError):
        RenderQueue(jobs=(make_job(prerequisites=(0,)),), blender="5.0", extension="0.1")
    with pytest.raises(CycleError):
        RenderQueue(jobs=(make_job(prerequisites=(1,)), make_job(prerequisites=(0,))), blender="5.0", extension="0.1")
    with pytest.raises(ValueError, match="raw"):
        RenderQueue(jobs=(make_job(raw_frames=(1, 2)), make_job(raw_source=0)), blender="5.0", extension="0.1")
    with pytest.raises(ValueError, match="raw"):
        RenderQueue(jobs=(make_job(raw_frames=()), make_job(prerequisites=(0,), raw_source=0)), blender="5.0", extension="0.1")


@pytest.mark.parametrize("change", [{"raw_frames": (1, 2, 3)}, {"tile": 512}, {"whole_output": True}, {"layer": "Hero"}])
def test_a_job_that_renders_otherwise_gives_its_queue_another_key(make_job: partial[Job], change: dict[str, object]) -> None:
    """Resuming reads progress by key, so frames of one job never count for a job that renders them differently."""
    plain, changed = (RenderQueue(jobs=(make_job(**fields),), blender="5.0", extension="0.1") for fields in ({}, change))
    assert plain.key != changed.key
    assert plain.key == msgspec.convert(msgspec.to_builtins(plain), RenderQueue).key


def test_schedule_distinguishes_sampled_and_sequential_order(make_job: partial[Job]) -> None:
    """`sampled=True` interleaves two lead frames per ready job before tail frames; `sampled=False` runs job by job."""
    queue = RenderQueue(
        jobs=(make_job(frames=Frames(start=1, end=4, step=1)), make_job(frames=Frames(start=10, end=13, step=1)), make_job(frames=Frames(start=20, end=21, step=1), prerequisites=(0,))),
        blender="5.0",
        extension="0.1",
    )
    assert tuple(Machine(sampled=False).schedule(queue)) == ((0, 1), (0, 2), (0, 3), (0, 4), (1, 10), (1, 11), (1, 12), (1, 13), (2, 20), (2, 21))
    assert tuple(Machine().schedule(queue)) == ((0, 1), (0, 2), (1, 10), (1, 11), (0, 3), (0, 4), (2, 20), (2, 21), (1, 12), (1, 13))


def test_sampled_schedule_keeps_a_movie_whole(make_job: partial[Job]) -> None:
    """One lead frame per job goes first, and a movie renders in one piece among them."""
    queue = RenderQueue(jobs=(make_job(), make_job(), make_job(whole_output=True), make_job(prerequisites=(0,))), blender="test", extension="test")
    assert tuple(Machine(sample_frames=1).schedule(queue)) == ((0, 1), (1, 1), (2, 1), (2, 2), (2, 3), (0, 2), (0, 3), (3, 1), (1, 2), (1, 3), (3, 2), (3, 3))


@given(data=strategies.data(), specs=strategies.lists(strategies.tuples(strategies.integers(1, 8), strategies.booleans()), min_size=2, max_size=6), samples=strategies.integers(0, 8))
def test_schedule_preserves_dependencies_frame_order_and_whole_outputs(make_job: partial[Job], data: strategies.DataObject, specs: list[tuple[int, bool]], samples: int) -> None:
    """Permuting job IDs makes a job's position independent of its prerequisites."""
    order = data.draw(strategies.permutations(range(len(specs))))
    edges = data.draw(strategies.sets(strategies.sampled_from(tuple(combinations(order, 2)))))
    jobs = tuple(
        make_job(frames=Frames(start=-2, end=3 * length - 5, step=3), prerequisites=tuple(sorted(source for source, target in edges if target == index)), whole_output=whole)
        for index, (length, whole) in enumerate(specs)
    )
    queue = RenderQueue(jobs=jobs, blender="5.4", extension="test")
    schedule = tuple(Machine(sample_frames=samples).schedule(queue))
    positions = {step: index for index, step in enumerate(schedule)}
    expected = tuple((part, 3 * frame - 2) for part, (count, _) in enumerate(specs) for frame in range(count))
    assert tuple(sorted(schedule)) == expected
    assert all(positions[left] < positions[right] for left, right in pairwise(expected) if left[0] == right[0])
    assert all(positions[source, 3 * specs[source][0] - 5] < positions[target, -2] for source, target in edges)
    assert all(positions[index, 3 * count - 5] - positions[index, -2] == count - 1 for index, (count, whole) in enumerate(specs) if whole)
