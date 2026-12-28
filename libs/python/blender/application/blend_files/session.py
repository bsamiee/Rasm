"""The file Blender has open: its state, and starting, opening and saving one."""

from collections.abc import Callable, Iterable
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import re
import sys
from typing import Self

import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.records.faults import Outcome
from rasm.records.files import make_folder

# --- [TYPES] ----------------------------------------------------------------------------


class BlendFile(msgspec.Struct, frozen=True, kw_only=True):
    """State of an open file, kept past the next load.

    `warnings` holds what Blender warned of while `open_blend` read it, such as overrides a resync deleted with the changes made to them.
    """

    path: Path | None
    version: tuple[int, int, int]
    is_dirty: bool
    use_autopack: bool
    autoexec_fail_message: str | None
    project: Path | None
    warnings: tuple[str, ...] = ()

    @classmethod
    def current(cls, data: bpy.types.BlendData | None = None, /) -> Self:
        """Reads the session's file, or the file another database was read from."""
        data = bpy.data if data is None else data
        version, project = data.version, data.project
        return cls(
            path=Path(data.filepath) if data.filepath else None,
            version=(version[0], version[1], version[2]),
            is_dirty=data.is_dirty,
            use_autopack=data.use_autopack,
            autoexec_fail_message=bpy.app.autoexec_fail_message or None,
            project=Path(project.root_path) if project is not None else None,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def new_blend(**options: OperatorValue) -> Outcome[BlendFile]:
    """Replaces the session with a new file, under the options of `bpy.ops.wm.read_homefile`."""
    return call_operator(bpy.ops.wm.read_homefile, options).map(lambda _: BlendFile.current())


def open_blend(path: Path, /, **options: OperatorValue) -> Outcome[BlendFile]:
    """Replaces the session with a file, under the options of `bpy.ops.wm.open_mainfile`.

    Returns:
        Ok(state of the file), or the operator's fault. A file opens without the libraries Blender cannot read, which `missing_data` names with all else it lacks.
    """
    answer, _, warnings = reported(lambda: loaded(lambda: call_operator(bpy.ops.wm.open_mainfile, {**options, "filepath": str(path)}), lambda: bpy.data.scenes))
    return answer.map(lambda _: msgspec.structs.replace(BlendFile.current(), warnings=warnings))


def save_blend(path: Path | None = None, /, **options: OperatorValue) -> Outcome[Path]:
    """Saves the session, creating the folder of a new file.

    Args:
        path: File to save as, under the options of `bpy.ops.wm.save_as_mainfile`. `None` saves in place, under those of `bpy.ops.wm.save_mainfile`.
        **options: Options of the operator, `copy=True` leaving the session on its own file.

    Returns:
        Ok(the file written), or the operator's fault.
    """
    if path is None:
        return call_operator(bpy.ops.wm.save_mainfile, options).map(lambda _: Path(bpy.data.filepath))
    target = Path(bpy.path.abspath(str(path)))
    saved = make_folder(target.parent).bind(lambda _: call_operator(bpy.ops.wm.save_as_mainfile, {**options, "filepath": str(target)}))
    return saved.map(lambda _: target if options.get("copy") is True else Path(bpy.data.filepath))


# --- [REPORTS]


def loaded(load: Callable[[], Outcome[object]], blocks: Callable[[], Iterable[bpy.types.ID]], /) -> Outcome[object]:
    """Runs a load, done once `blocks` lists a new data-block. Blender raises for a library among the ones it read that it could not, with everything else in place."""
    before = frozenset(block.session_uid for block in blocks())
    return load().or_else_with(lambda faults: Error(faults) if before.issuperset(block.session_uid for block in blocks()) else Ok(None))


def reported[T](run: Callable[[], Outcome[T]], /) -> tuple[Outcome[T], str, tuple[str, ...]]:
    """Returns what `run` answers, what Blender printed meanwhile, and the warnings in it and in the window manager's list, which holds those of an operator another one ran."""

    def listed() -> dict[int, str]:
        manager = bpy.context.window_manager
        return {row.session_uid: row.message for row in (manager.reports if manager is not None else ()) if row.type == "WARNING"}

    earlier = listed()
    with redirect_stdout(StringIO()) as printed:
        answer = run()
    text, label = printed.getvalue(), re.escape(bpy.app.translations.pgettext_rpt("Warning"))
    if sys.stdout is not None:
        sys.stdout.write(text)
    warnings = (*re.findall(rf"(?m)^(?:{label}|[\d:]+ \| WARNING): (.+)$", text), *(message for uid, message in listed().items() if uid not in earlier))
    return answer, text, tuple(dict.fromkeys(warnings))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "new_blend", "open_blend", "save_blend"]
