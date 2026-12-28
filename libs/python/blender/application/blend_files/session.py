"""The file Blender has open: its state, and starting, opening and saving one."""

from pathlib import Path
from typing import Self

import bpy
import msgspec

from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.records.faults import Outcome
from rasm.records.files import make_folder

# --- [TYPES] ----------------------------------------------------------------------------


class BlendFile(msgspec.Struct, frozen=True, kw_only=True):
    """State of an open file, kept past the next load."""

    path: Path | None
    version: tuple[int, int, int]
    is_dirty: bool
    use_autopack: bool
    autoexec_fail_message: str | None
    project: Path | None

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
    """Replaces the session with a file, under the options of `bpy.ops.wm.open_mainfile`."""
    return call_operator(bpy.ops.wm.open_mainfile, {**options, "filepath": str(path)}).map(lambda _: BlendFile.current())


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "new_blend", "open_blend", "save_blend"]
