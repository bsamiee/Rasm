"""Solvers under changing settings, against a world whose travel can be added up by hand."""

from collections.abc import Callable, Mapping
import gc
from unittest.mock import create_autospec
from weakref import ref

from expression import Ok
import pytest

from rasm.records.faults import Outcome
from rasm.solvers.library import SolverLibrary
from rasm.solvers.timelines import Settings, Timeline
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


class State:
    """What a world hands out for one time."""


class World:
    """Simulation with one solver, a mote the wind carries: each frame it travels the wind that holds, times the frame.

    It keeps every state, lets an edit hold from the next frame it solves, and drops the states after it, as `simulation/world.h` promises.
    """

    def __init__(self) -> None:
        """Holds a world nobody has started."""
        self.begun, self.solved, self.standing = 0, 0, 0
        self.frame, self.earliest = 1.0, 0.0
        self.winds, self.travel = {0: 0.0}, {0: 0.0}

    def start(self, *, frame: float, **_: int) -> Outcome[World]:
        """Stands at 0 seconds with nothing solved."""
        self.begun, self.standing, self.frame, self.travel = self.begun + 1, 0, frame, {0: 0.0}
        return Ok(self)

    def add(self, _kind: str, /, *, scene: Mapping[str, float]) -> Outcome[World]:
        """Adds the mote under a wind."""
        self.winds = {0: scene["wind"]}
        return Ok(self)

    def edit(self, *, scene: Mapping[str, float]) -> Outcome[None]:
        """Changes the wind from the next frame on."""
        self.winds = {frame: held for frame, held in self.winds.items() if frame <= self.standing} | {self.standing + 1: scene["wind"]}
        self.travel = {frame: held for frame, held in self.travel.items() if frame <= self.standing}
        return Ok(None)

    def advance(self, time: float, /, **_: object) -> Outcome[State]:
        """Solves the frames it lacks."""
        self.standing = round(time / self.frame)
        for frame in range(1, self.standing + 1):
            if frame not in self.travel:
                self.solved += 1
                self.travel[frame] = self.travel[frame - 1] + self.winds[max(start for start in self.winds if start <= frame)]
        return Ok(State())


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def world() -> World:
    """World that has solved nothing."""
    return World()


def blown(world: World, wind: Callable[[float], float], /, *, frame: float = 1.0) -> Timeline:
    """Timeline of the mote under a wind that depends on the second."""
    library = create_autospec(SolverLibrary, instance=True)
    library.start.side_effect = world.start
    return Timeline(library=library, frame=frame, history=0, settings=mote(wind))


def mote(wind: Callable[[float], float], /) -> Mapping[str, Settings]:
    """Settings of the mote under a wind."""
    return {"mote": Settings(kind="mote", driven=lambda time: {"scene": {"wind": wind(time)}})}


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("path", [(6,), (2, 6), (9, 6), (1, 2, 3, 9, 4, 6)])
def test_a_time_shows_the_same_state_on_every_way_there(world: World, path: tuple[int, ...]) -> None:
    """A wind of 1 that turns to 5 at the fourth second has carried the mote 3 + 3 * 5 by the sixth, whatever was looked at before."""
    timeline = blown(world, lambda time: 1.0 if time < 4 else 5.0)
    for time in path:
        settled(timeline.at(time))
    assert world.travel[6] == 18.0


def test_a_wind_changed_in_the_middle_is_solved_again_from_there_alone(world: World) -> None:
    """Frames before the change stay as they were, and those after it are those of a run that always had it."""
    timeline = blown(world, lambda _: 1.0)
    settled(timeline.at(8))
    settled(timeline.edit(mote(lambda time: 1.0 if time < 5 else 3.0)))
    settled(timeline.at(8))
    assert (world.travel[8], world.solved) == (4 * 1.0 + 4 * 3.0, 8 + 4)


def test_a_change_of_the_start_begins_anew(world: World) -> None:
    """Settings that differ at 0 seconds give the run that starts with them."""
    timeline = blown(world, lambda _: 1.0)
    settled(timeline.at(3))
    settled(timeline.edit(mote(lambda _: 2.0)))
    settled(timeline.at(3))
    assert (world.travel[3], world.begun) == (6.0, 2)


def test_a_state_whose_time_comes_back_rounded_is_still_held(world: World) -> None:
    """A world that keeps its states from the third frame on and gives that time a little late is neither started over to show it nor to change the frame after it."""
    timeline = blown(world, lambda _: 1.0, frame=0.1)
    settled(timeline.at(0.5))
    world.earliest = 0.3001
    settled(timeline.edit(mote(lambda time: 1.0 if time < 0.35 else 3.0)))
    settled(timeline.at(0.3))
    assert world.begun == 1


def test_a_frame_ends_with_its_last_holder(world: World) -> None:
    """Frames hold textures of the GPU, so none waits for a collection."""
    timeline = blown(world, lambda time: time)
    gc.disable()
    try:
        frame = ref(settled(timeline.at(5)))
        assert frame() is None
    finally:
        gc.enable()
