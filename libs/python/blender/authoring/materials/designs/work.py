"""Bakes and exports taken in steps on the main loop, so an artist goes on working while they run."""

from collections import deque
from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass, field
from functools import cache, wraps
from pathlib import Path
from typing import Final, Self

import bpy
from expression import Error, Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import CapturedContext
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.operators import call_operator
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.progress import run_steps
from rasm.textures.materials.library import MaterialLibrary

# --- [TYPES] ----------------------------------------------------------------------------

type Steps = Generator[float, None, Outcome[OperatorResult]]


class _Session(msgspec.Struct, frozen=True, eq=False):
    """The shader library of one enabled extension, opened when first used."""

    library: Callable[[], Outcome[MaterialLibrary]]

    @classmethod
    @contextmanager
    def held(cls, addon: Addon, /) -> Generator[Self]:
        """Keeps the library open until the extension is disabled."""

        @cache
        def library() -> Outcome[MaterialLibrary]:
            return MaterialLibrary.open(archives=Path(bpy.utils.extension_path_user(addon.package, path="material_pipelines", create=True)))

        try:
            yield cls(library)
        finally:
            library.cache_clear()


@dataclass(slots=True, eq=False)
class _Piece:
    """One piece of work with the editor it was asked for in."""

    steps: Steps
    captured: CapturedContext | None


@dataclass(slots=True, eq=False)
class MaterialWork:
    """Work of one extension, a piece after the other, with the share of the first one done.

    A piece ends inside an operator, which gives its result one undo step and reports it. Loading a file,
    undoing and disabling the extension stop all of it, as each piece holds data of the open file.
    """

    addon: Addon
    share: float = 0.0
    _pieces: deque[_Piece] = field(default_factory=deque)

    @property
    def running(self) -> bool:
        """Whether a piece is waiting or being done."""
        return bool(self._pieces)

    def start(self, steps: Steps, /) -> None:
        """Adds a piece, which runs once those before it are done."""
        self._pieces.append(_Piece(steps, self.addon.scheduler.captured()))
        self.addon.scheduler.repeat(self.advance, persistent=False)

    def advance(self) -> Outcome[float | None]:
        """Takes one step of the first piece, and has the operator take the last one."""
        if not self._pieces:
            return Ok(None)
        piece = self._pieces[0]
        override = nullcontext() if piece.captured is None else piece.captured.override()
        if override is None:
            self._drop()
            return Error(Fault.of(Reason.ABSENT, "material work", member="window or editor it was started in"))
        with override:
            try:
                self.share = next(piece.steps)
            except StopIteration as finished:
                piece.steps, self.share = _returning(finished.value), 1.0
            except (ReferenceError, RuntimeError) as error:
                self._drop()
                return Error(Fault.of(Reason.FAILED, "material work", error))
            ended = call_operator(finish_material_work.idname(self.addon), {}, undo=True).map(lambda _: None) if self.share >= 1.0 else Ok(None)
        for window in bpy.context.window_manager.windows if bpy.context.window_manager is not None else ():
            for area in window.screen.areas:
                if area.type == "PROPERTIES":
                    area.tag_redraw()
        return ended.map(lambda _: 0.0 if self._pieces else None)

    def finish(self) -> Outcome[OperatorResult]:
        """Takes the steps the first piece has left."""
        if not self._pieces:
            return Ok(Cancelled(reason="Nothing is being formed"))
        piece = self._pieces.popleft()
        self.share = 0.0
        return run_steps(piece.steps)

    def _drop(self) -> None:
        self._pieces.popleft().steps.close()
        self.share = 0.0

    def close(self) -> None:
        """Stops every piece, with nothing in the file changed by those not finished."""
        while self._pieces:
            self._drop()


@contextmanager
def _working(addon: Addon, /) -> Generator[MaterialWork]:
    work = MaterialWork(addon)
    try:
        yield work
    finally:
        work.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _returning(result: Outcome[OperatorResult], /) -> Steps:
    yield 1.0
    return result


def in_steps[T: bpy.types.PropertyGroup](work: Callable[[Call[T]], Outcome[Steps]], /) -> Callable[[Call[T]], Outcome[OperatorResult]]:
    """Returns the function of an operator whose work goes on after a press, and runs to its end inside the call of a script.

    The function reads the settings of the operator before it returns the steps, as they end with the press.
    """

    @wraps(work)
    def run(call: Call[T], /) -> Outcome[OperatorResult]:
        pressed = call.options is not None and call.options.is_invoke and not bpy.app.background
        return work(call).map(WORK[call.addon].start).map(lambda _: Finished()) if pressed else work(call).bind(run_steps)

    return run


@Operator.of(label="Material Bake", options=frozenset({"UNDO", "INTERNAL"}))
def finish_material_work(call: Call) -> Outcome[OperatorResult]:
    """Shows what was formed, or writes the last of its files."""
    return WORK[call.addon].finish()


@Operator.of(icon="CANCEL", options=frozenset({"INTERNAL"}))
def stop_material_work(call: Call) -> Outcome[OperatorResult]:
    """Stops the bakes and exports being formed. Files already finished stay."""
    WORK[call.addon].close()
    return Ok(Finished())


# --- [COMPOSITION] ----------------------------------------------------------------------

LIBRARY: Final = Resource[_Session](made=_Session.held)
WORK: Final = Resource[MaterialWork](made=_working, file_scoped=True)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
