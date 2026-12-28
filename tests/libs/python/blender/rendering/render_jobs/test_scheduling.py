"""Tasks of a queue: their order, their tiles, and the identity a job keeps through an edit."""

from functools import partial
from graphlib import CycleError
from itertools import combinations, pairwise

from expression import NOTHING, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, Job, MarkedCamera, Marker, RenderQueue, Task, tile_regions
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FRAMES]


def test_frames_range_validation_and_step_semantics() -> None:
    """Frames refuses start > end, treats step=0 as a single frame at start, and preserves negative ranges."""
    with pytest.raises(ValueError, match="10"):
        Frames(start=10, end=5, step=1)
    with pytest.raises(msgspec.ValidationError, match=">= 0"):
        msgspec.convert({"start": 1, "end": 5, "step": -1}, Frames)
    assert list(Frames(start=7, end=20, step=0).numbers) == [7]
    assert list(Frames(start=-6, end=-2, step=2).numbers) == [-6, -4, -2]


def test_marked_camera_resolves_markers_before_first_between_and_fallback() -> None:
    """MarkedCamera picks the latest marker <= frame, falls back to the earliest marker before the first, then scene camera."""
    camera = MarkedCamera(camera="SceneCam", markers=(Marker(frame=20, camera="CamB"), Marker(frame=10, camera="CamA"), Marker(frame=30, camera="CamA")))
    assert tuple(map(camera.at, (1, 10, 19, 20, 29, 50))) == tuple(map(Some, ("CamA", "CamA", "CamA", "CamB", "CamB", "CamA")))
    assert camera.names == ("CamB", "CamA")
    assert (MarkedCamera(camera="SceneCam").at(5), MarkedCamera().at(5)) == (Some("SceneCam"), NOTHING)


def test_neighbors_stop_at_the_range_and_at_each_camera_cut() -> None:
    """The first marker shows before its frame too, so it cuts nothing, and frames on either side of a later one are no neighbors."""
    frames = Frames(start=1, end=9, step=4)
    camera = MarkedCamera(markers=(Marker(frame=3, camera="A"), Marker(frame=6, camera="B")))
    assert [frames.neighbors(frame, camera) for frame in (1, 3, 5, 6, 9)] == [(None, 2), (2, 4), (4, None), (None, 7), (8, None)]
    assert frames.neighbors(6, FixedCamera(camera="A")) == (5, 7)


# --- [JOBS]


def test_render_queue_refuses_out_of_range_cyclic_and_orphan_raw_prerequisites(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """RenderQueue enforces valid prerequisite indices, DAG acyclicity, and producer raw_frames for raw_source."""
    with pytest.raises(ValueError, match="1"):
        make_queue(jobs=(make_job(prerequisites=(1,)),))
    with pytest.raises(CycleError):
        make_queue(jobs=(make_job(prerequisites=(1,)), make_job(prerequisites=(0,))))
    with pytest.raises(ValueError, match="raw"):
        make_queue(jobs=(make_job(raw_frames=(1, 2)), make_job(raw_source=0)))
    with pytest.raises(ValueError, match="raw"):
        make_queue(jobs=(make_job(raw_frames=()), make_job(prerequisites=(0,), raw_source=0)))


@pytest.mark.parametrize("change", [{"whole_output": True}, {"layer": "Hero"}, {"digest": bytes(31) + b"1"}, {"samples": 64}, {"output_root": "/takes/2"}])
def test_a_job_that_renders_otherwise_gets_another_key(make_job: partial[Job], make_queue: partial[RenderQueue], change: dict[str, object]) -> None:
    """Finished frames are held by job key, so those of one job never count for a job that shows something else."""
    assert make_queue(jobs=(make_job(),)).keys != make_queue(jobs=(make_job(**change),)).keys


def test_a_job_keeps_its_key_when_the_queue_around_it_changes(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """More frames, smaller tiles, another position and a renumbered source leave finished frames standing. A movie is one file, so its range is part of it."""
    producer, reader = make_job(scene="Source", raw_frames=(1, 2, 3)), make_job(scene="Blend", prerequisites=(1,), raw_source=1)
    queue = make_queue(jobs=(make_job(scene="Other"), producer, reader))
    arranged = settled(queue.arranged((1, 2)))
    assert arranged.keys == queue.keys[1:]
    assert (arranged.jobs[1].prerequisites, arranged.jobs[1].raw_source) == ((0,), 0)
    longer = Frames(start=1, end=9, step=1)
    assert make_queue(jobs=(make_job(frames=longer, tile=512),)).keys == make_queue(jobs=(make_job(),)).keys
    assert make_queue(jobs=(make_job(frames=longer, whole_output=True),)).keys != make_queue(jobs=(make_job(whole_output=True),)).keys


@pytest.mark.parametrize("order", [(), (0, 0), (2,), (0, 3), (-1, 0)])
def test_an_arrangement_that_breaks_the_queue_is_refused(make_job: partial[Job], make_queue: partial[RenderQueue], order: tuple[int, ...]) -> None:
    """No job, a job twice, one without its prerequisite, and positions outside the queue."""
    refused(make_queue(jobs=(make_job(), make_job(scene="B"), make_job(scene="C", prerequisites=(0,)))).arranged(order), Reason.OUTSIDE)


# --- [TASKS]


@given(pixels=strategies.tuples(strategies.integers(1, 40), strategies.integers(1, 40)), side=strategies.integers(1, 24))
def test_tiles_cover_every_pixel_once_in_rows_from_the_bottom_left(pixels: tuple[int, int], side: int) -> None:
    """Tiles at the far edges are cut to the picture."""
    regions = tile_regions(pixels, side)
    covered = [(x, y) for left, bottom, width, height in regions for y in range(bottom, bottom + height) for x in range(left, left + width)]
    assert sorted(covered) == [(x, y) for x in range(pixels[0]) for y in range(pixels[1])]
    assert [region[:2] for region in regions] == sorted((region[:2] for region in regions), key=lambda corner: corner[::-1])
    assert max(max(region[2:]) for region in regions) <= side


def test_lead_frames_of_ready_jobs_go_first_and_a_movie_is_one_task(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """Each job shows its first frames as soon as it is ready, before any other goes on, and a frame follows its tiles."""
    queue = make_queue(
        jobs=(
            make_job(scene="Wide", pixels=(200, 100), tile=100, frames=Frames(start=1, end=2, step=1)),
            make_job(scene="Plain"),
            make_job(scene="Movie", whole_output=True),
            make_job(scene="After", prerequisites=(0,), frames=Frames(start=8, end=8, step=1)),
        )
    )

    def listed(lead_frames: int) -> list[tuple[str, int, int | None]]:
        return [(queue.keyed[task.job].scene, task.frame, task.tile) for task in queue.tasks(lead_frames)]

    first, second = ([("Wide", frame, 0), ("Wide", frame, 1), ("Wide", frame, None)] for frame in (1, 2))
    after, movie = ("After", 8, None), ("Movie", 1, None)
    assert listed(1) == [*first, ("Plain", 1, None), movie, *second, after, ("Plain", 2, None), ("Plain", 3, None)]
    assert listed(0) == [*first, *second, *(("Plain", frame, None) for frame in (1, 2, 3)), movie, after]


@given(data=strategies.data(), counts=strategies.lists(strategies.integers(1, 8), min_size=2, max_size=6), lead_frames=strategies.integers(0, 8))
def test_tasks_keep_dependencies_and_frame_order(make_job: partial[Job], make_queue: partial[RenderQueue], data: strategies.DataObject, counts: list[int], lead_frames: int) -> None:
    """Permuting job IDs makes a job's position independent of its prerequisites."""
    order = data.draw(strategies.permutations(range(len(counts))))
    edges = data.draw(strategies.sets(strategies.sampled_from(tuple(combinations(order, 2)))))
    queue = make_queue(
        jobs=tuple(
            make_job(scene=str(index), frames=Frames(start=-2, end=3 * count - 5, step=3), prerequisites=tuple(sorted(source for source, target in edges if target == index)))
            for index, count in enumerate(counts)
        )
    )
    tasks = queue.tasks(lead_frames)
    positions = {task: index for index, task in enumerate(tasks)}
    expected = [Task(job=queue.keys[part], frame=3 * frame - 2) for part, count in enumerate(counts) for frame in range(count)]
    assert sorted(tasks, key=expected.index) == expected
    assert all(positions[left] < positions[right] for left, right in pairwise(expected) if left.job == right.job)
    assert all(positions[left] < positions[right] for source, target in edges for left in tasks for right in tasks if (left.job, right.job) == (queue.keys[source], queue.keys[target]))
