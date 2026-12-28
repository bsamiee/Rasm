"""Frame dependencies, camera selection and the order of tasks."""

from collections import Counter
from collections.abc import Callable
from graphlib import CycleError
from itertools import chain, combinations, pairwise

from expression import NOTHING, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm.render_jobs.queues.jobs import Frames, JobCamera, Marker, RenderQueue, Task
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _listed(queue: RenderQueue, scout_frames: int) -> tuple[tuple[int, int], ...]:
    """Reads the order of tasks as job positions and frames."""
    return tuple((queue.keys.index(task.job), task.frame) for task in queue.tasks(scout_frames))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [FRAMES]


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
    """A job picks the latest marker <= frame, falls back to the earliest marker before the first, then scene camera."""
    camera = JobCamera(camera="SceneCam", markers=(Marker(frame=20, camera="CamB"), Marker(frame=10, camera="CamA"), Marker(frame=30, camera="CamC")))
    assert tuple(map(camera.at, (1, 10, 19, 20, 29, 50))) == tuple(map(Some, ("CamA", "CamA", "CamA", "CamB", "CamB", "CamC")))
    assert JobCamera(camera="SceneCam").at(5) == Some("SceneCam")
    assert JobCamera().at(5) == NOTHING


def test_a_marker_that_names_the_camera_already_shown_cuts_nothing() -> None:
    """Frames on either side of it stay neighbors, and those on either side of another camera do not."""
    camera = JobCamera(markers=tuple(Marker(frame=frame, camera=name) for frame, name in ((3, "A"), (5, "A"), (6, "B"), (8, "B"))))
    assert [Frames(start=1, end=9, step=1).neighbors(frame, camera) for frame in (5, 6, 8)] == [(4, None), (None, 7), (7, 9)]


# --- [JOBS]


def test_render_queue_refuses_out_of_range_cyclic_and_orphan_raw_prerequisites(make_queue: Callable[..., RenderQueue]) -> None:
    """RenderQueue enforces valid prerequisite indices, DAG acyclicity, and producer raw_frames for raw_source."""
    with pytest.raises(ValueError, match="1"):
        make_queue({"prerequisites": (1,)})
    with pytest.raises(CycleError):
        make_queue({"prerequisites": (0,)})
    with pytest.raises(CycleError):
        make_queue({"prerequisites": (1,)}, {"prerequisites": (0,)})
    with pytest.raises(ValueError, match="raw"):
        make_queue({"raw_frames": (1, 2)}, {"raw_source": 0})
    with pytest.raises(ValueError, match="raw"):
        make_queue({"raw_frames": ()}, {"prerequisites": (0,), "raw_source": 0})


def test_render_queue_key_changes_with_temporal_fields(make_queue: Callable[..., RenderQueue]) -> None:
    """Adding raw frames changes the queue key."""
    assert make_queue().key != make_queue({"raw_frames": (1, 2, 3)}).key


def test_a_job_keeps_its_key_when_the_queue_around_it_changes(make_queue: Callable[..., RenderQueue]) -> None:
    """Finished frames are held by job key. More frames, smaller tiles, another position and a renumbered source leave them standing, and another scene does not."""
    queue = make_queue({"scene": "Other"}, {"scene": "Source", "raw_frames": (1, 2, 3)}, {"scene": "Blend", "prerequisites": (1,), "raw_source": 1})
    arranged = settled(queue.arranged((1, 2)))
    assert arranged.keys == queue.keys[1:]
    assert (arranged.jobs[1].prerequisites, arranged.jobs[1].raw_source) == ((0,), 0)
    assert make_queue({"frames": Frames(start=1, end=9, step=1), "tile": 512}).keys == make_queue().keys
    assert make_queue({"digest": bytes(31) + b"1"}).keys != make_queue().keys


# --- [TASKS]


def test_tasks_distinguish_scouted_and_sequential_order(make_queue: Callable[..., RenderQueue]) -> None:
    """Two scout frames per ready job go before the rest of any, and without them the queue runs job by job."""
    queue = make_queue(
        {"scene": "First", "frames": Frames(start=1, end=4, step=1)},
        {"scene": "Second", "frames": Frames(start=10, end=13, step=1)},
        {"scene": "Third", "frames": Frames(start=20, end=21, step=1), "prerequisites": (0,)},
    )
    assert _listed(queue, 0) == ((0, 1), (0, 2), (0, 3), (0, 4), (1, 10), (1, 11), (1, 12), (1, 13), (2, 20), (2, 21))
    assert _listed(queue, 2) == ((0, 1), (0, 2), (1, 10), (1, 11), (0, 3), (0, 4), (2, 20), (2, 21), (1, 12), (1, 13))


def test_scouted_order_uses_the_given_frame_count_and_keeps_a_movie_together(make_queue: Callable[..., RenderQueue]) -> None:
    """One scout frame of each ready job goes first, and a movie is one task under its first frame."""
    queue = make_queue({"scene": "First"}, {"scene": "Second"}, {"scene": "Movie", "whole_output": True}, {"scene": "After", "prerequisites": (0,)})
    assert _listed(queue, 1) == ((0, 1), (1, 1), (2, 1), (0, 2), (0, 3), (3, 1), (1, 2), (1, 3), (3, 2), (3, 3))


@given(data=strategies.data(), specs=strategies.lists(strategies.tuples(strategies.integers(1, 8), strategies.booleans()), min_size=2, max_size=6), scout_frames=strategies.integers(0, 8))
def test_tasks_preserve_dependencies_frame_order_and_whole_outputs(make_queue: Callable[..., RenderQueue], data: strategies.DataObject, specs: list[tuple[int, bool]], scout_frames: int) -> None:
    """Permuting job IDs makes a job's position independent of its prerequisites."""
    order = data.draw(strategies.permutations(range(len(specs))))
    edges = data.draw(strategies.sets(strategies.sampled_from(tuple(combinations(order, 2)))))
    queue = make_queue(
        *(
            {"scene": str(index), "frames": Frames(start=-2, end=3 * length - 5, step=3), "prerequisites": tuple(sorted(source for source, target in edges if target == index)), "whole_output": whole}
            for index, (length, whole) in enumerate(specs)
        )
    )
    tasks = queue.tasks(scout_frames)
    positions = {task: index for index, task in enumerate(tasks)}
    expected = tuple(tuple(Task(job=key, frame=3 * frame - 2) for frame in range(1 if whole else length)) for key, (length, whole) in zip(queue.keys, specs, strict=True))
    assert Counter(tasks) == Counter(chain.from_iterable(expected))
    assert all(positions[left] < positions[right] for frames in expected for left, right in pairwise(frames))
    assert all(positions[expected[source][-1]] < positions[expected[target][0]] for source, target in edges)
