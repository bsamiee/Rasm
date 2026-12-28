"""Current file state, saving and scheduled file operations."""

from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, OperatorFunction, OperatorValue
from rasm.records.faults import Fault, Outcome
from rasm.records.files import make_folder
from rasm.records.transactions import unwrap

# --- [TYPES] ----------------------------------------------------------------------------


class BlendFile(msgspec.Struct, frozen=True, kw_only=True):
    """Session file state safe across loads."""

    path: Option[Path]
    dirty: bool
    version: tuple[int, int, int]
    autopack: bool
    blocked: Option[str]
    project: Path | None = None

    @classmethod
    def read(cls, data: bpy.types.BlendData | None = None, /) -> Self:
        """Returns current file state."""
        data = bpy.data if data is None else data
        version = data.version
        return cls(
            path=option.of_optional(data.filepath or None).map(Path),
            dirty=data.is_dirty,
            version=(version[0], version[1], version[2]),
            autopack=data.use_autopack,
            blocked=option.of_optional(bpy.app.autoexec_fail_message or None),
            project=Path(project.root_path) if (project := data.project) is not None else None,
        )


@dataclass(slots=True, kw_only=True, eq=False)
class Pending[T]:
    """A file operation advanced by the main-thread scheduler."""

    target: Path
    poll: Callable[[], Outcome[Option[T]]]
    finished: Callable[[Outcome[T]], Outcome[object] | None] | None
    cancel: Callable[[], None] = lambda: None

    def advanced(self) -> Outcome[Option[Self]]:
        """Polls once and returns a continuation while work remains."""
        if self.finished is None:
            return Ok(NOTHING)
        try:
            step = self.poll()
        except (OSError, ReferenceError, RuntimeError) as cause:
            step = Error(Fault.of(BlenderReason.REFUSED, self.target, cause))
        match step:
            case Ok(Some(value)):
                return self._finish(Ok(value)).map(lambda _: NOTHING)
            case Ok():
                return Ok(Some(self))
            case Error() as error:
                return self._finish(error).map(lambda _: NOTHING)

    def _finish(self, result: Outcome[T], /) -> Outcome[object]:
        callback, self.finished = self.finished, None
        reported = callback(result) if callback is not None else None
        return result if reported is None else reported

    def close(self) -> None:
        """Cancels outstanding work and reports cancellation."""
        if self.finished is None:
            return
        cancelled = Fault.of(BlenderReason.CANCELLED, self.target)
        try:
            self.cancel()
        finally:
            answer = self._finish(Error(cancelled))
        match answer:
            case Error(faults) if faults == cancelled:
                return
            case result:
                unwrap(result)


# --- [OPERATIONS] -----------------------------------------------------------------------


def opened(path: Path, /, **params: OperatorValue) -> Outcome[BlendFile]:
    """Opens a blend and reads the replacement session."""
    return call_operator(bpy.ops.wm.open_mainfile, {**params, "filepath": str(path)}).map(lambda _: BlendFile.read())


def saved(path: Path, operator: OperatorFunction = bpy.ops.wm.save_as_mainfile, /, **params: OperatorValue) -> Outcome[Path]:
    """Saves the session through a save operator and its keywords, returning the file written."""
    return make_folder(path.parent).bind(lambda _: call_operator(operator, {**params, "filepath": str(path)})).map(lambda _: path if params.get("copy") is True else Path(bpy.data.filepath))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "Pending", "opened", "saved"]
