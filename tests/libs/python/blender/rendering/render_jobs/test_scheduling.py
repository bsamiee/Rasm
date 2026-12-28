"""Tasks of a queue: their order, their tiles, and the identity a job keeps through an edit."""

from collections.abc import Callable
from itertools import combinations, pairwise

from expression import NOTHING, Some
from hypothesis import given, strategies
import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, MarkedCamera, Marker, RenderQueue, Task, tile_regions
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CAMERAS]


def test_a_frame_renders_through_the_last_marker_and_neighbors_stop_where_the_camera_changes() -> None:
    """Blender shows the first marker's camera before its frame too, and the scene's own only without markers. One that names the camera already shown cuts nothing."""
    markers = tuple(Marker(frame=frame, camera=camera) for frame, camera in ((6, "B"), (3, "A"), (8, "B"), (5, "A")))
    frames, camera = Frames(start=1, end=9, step=4), MarkedCamera(camera="Scene", markers=markers)
    assert [camera.at(frame) for frame in (1, 3, 5, 6, 9)] == [Some("A"), Some("A"), Some("A"), Some("B"), Some("B")]
    assert [frames.neighbors(frame, camera) for frame in (1, 3, 5, 6, 8, 9)] == [(None, 2), (2, 4), (4, None), (None, 7), (7, 9), (8, None)]
    assert frames.neighbors(6, FixedCamera(camera="A")) == (5, 7)
    assert (MarkedCamera(camera="Scene").at(5), MarkedCamera().at(5)) == (Some("Scene"), NOTHING)


# --- [JOBS]


@pytest.mark.parametrize(
    "changes, reason",
    [
        (({"prerequisites": (1,)},), "1"),
        (({"prerequisites": (1,)}, {"prerequisites": (0,)}), "cycle"),
        (({"raw_frames": (1, 2)}, {"raw_source": 0}), "raw"),
        (({}, {"prerequisites": (0,), "raw_source": 0}), "raw"),
    ],
    ids=["missing job", "cycle", "source not waited for", "source without frames"],
)
def test_a_queue_whose_jobs_can_never_start_is_refused(make_queue: Callable[..., RenderQueue], changes: tuple[dict[str, object], ...], reason: str) -> None:
    """A saved queue someone wrote by hand is read with the same rules."""
    with pytest.raises(ValueError, match=reason):
        make_queue(*changes)


def test_a_job_keeps_its_key_when_the_queue_around_it_changes(make_queue: Callable[..., RenderQueue]) -> None:
    """Finished frames are held by job key. More frames, smaller tiles, another position and a renumbered source leave them standing."""
    queue = make_queue({"scene": "Other"}, {"scene": "Source", "raw_frames": (1, 2, 3)}, {"scene": "Blend", "prerequisites": (1,), "raw_source": 1})
    arranged = settled(queue.arranged((1, 2)))
    assert arranged.keys == queue.keys[1:]
    assert (arranged.jobs[1].prerequisites, arranged.jobs[1].raw_source) == ((0,), 0)
    assert make_queue({"frames": Frames(start=1, end=9, step=1), "tile": 512}).keys == make_queue().keys


def test_a_job_that_shows_something_else_gets_another_key(make_queue: Callable[..., RenderQueue]) -> None:
    """A movie is one file, so its range is part of it."""
    movie, longer = {"whole_output": True}, {"whole_output": True, "frames": Frames(start=1, end=9, step=1)}
    queue = make_queue({}, {"layer": "Hero"}, {"digest": bytes(31) + b"1"}, {"samples": 64}, {"output_root": "/takes/2"}, movie, longer)
    assert len(queue.keyed) == len(queue.jobs)


@pytest.mark.parametrize("order", [(), (0, 0), (2,), (0, 3), (-1, 0)])
def test_an_arrangement_that_breaks_the_queue_is_refused(make_queue: Callable[..., RenderQueue], order: tuple[int, ...]) -> None:
    """No job, a job twice, one without its prerequisite, and positions outside the queue."""
    refused(make_queue({}, {"scene": "B"}, {"scene": "C", "prerequisites": (0,)}).arranged(order), Reason.OUTSIDE)


# --- [TASKS]


@given(pixels=strategies.tuples(strategies.integers(1, 40), strategies.integers(1, 40)), side=strategies.integers(1, 24))
def test_tiles_cover_every_pixel_once_in_rows_from_the_bottom_left(pixels: tuple[int, int], side: int) -> None:
    """Tiles at the far edges are cut to the picture."""
    regions = tile_regions(pixels, side)
    covered = [(x, y) for left, bottom, width, height in regions for y in range(bottom, bottom + height) for x in range(left, left + width)]
    assert sorted(covered) == [(x, y) for x in range(pixels[0]) for y in range(pixels[1])]
    assert [region[:2] for region in regions] == sorted((region[:2] for region in regions), key=lambda corner: corner[::-1])
    assert max(max(region[2:]) for region in regions) <= side


def test_lead_frames_of_ready_jobs_go_first_and_a_movie_is_one_task(make_queue: Callable[..., RenderQueue]) -> None:
    """Each job shows its first frames as soon as it is ready, before any other goes on, and a frame follows its tiles."""
    queue = make_queue(
        {"scene": "Wide", "pixels": (200, 100), "tile": 100, "frames": Frames(start=1, end=2, step=1)},
        {"scene": "Plain"},
        {"scene": "Movie", "whole_output": True},
        {"scene": "After", "prerequisites": (0,), "frames": Frames(start=8, end=20, step=0)},
    )

    def listed(lead_frames: int) -> list[tuple[str, int, int | None]]:
        return [(queue.keyed[task.job].scene, task.frame, task.tile) for task in queue.tasks(lead_frames)]

    first, second = ([("Wide", frame, 0), ("Wide", frame, 1), ("Wide", frame, None)] for frame in (1, 2))
    after, movie = ("After", 8, None), ("Movie", 1, None)
    assert listed(1) == [*first, ("Plain", 1, None), movie, *second, after, ("Plain", 2, None), ("Plain", 3, None)]
    assert listed(0) == [*first, *second, *(("Plain", frame, None) for frame in (1, 2, 3)), movie, after]


@given(data=strategies.data(), counts=strategies.lists(strategies.integers(1, 8), min_size=2, max_size=6), lead_frames=strategies.integers(0, 8))
def test_tasks_keep_dependencies_and_frame_order(make_queue: Callable[..., RenderQueue], data: strategies.DataObject, counts: list[int], lead_frames: int) -> None:
    """Permuting job IDs makes a job's position independent of its prerequisites."""
    order = data.draw(strategies.permutations(range(len(counts))))
    edges = data.draw(strategies.sets(strategies.sampled_from(tuple(combinations(order, 2)))))
    queue = make_queue(
        *(
            {"scene": str(index), "frames": Frames(start=-2, end=3 * count - 5, step=3), "prerequisites": tuple(sorted(source for source, target in edges if target == index))}
            for index, count in enumerate(counts)
        )
    )
    tasks = queue.tasks(lead_frames)
    positions = {task: index for index, task in enumerate(tasks)}
    expected = [Task(job=queue.keys[part], frame=3 * frame - 2) for part, count in enumerate(counts) for frame in range(count)]
    assert sorted(tasks, key=expected.index) == expected
    assert all(positions[left] < positions[right] for left, right in pairwise(expected) if left.job == right.job)
    assert all(positions[left] < positions[right] for source, target in edges for left in tasks for right in tasks if (left.job, right.job) == (queue.keys[source], queue.keys[target]))
