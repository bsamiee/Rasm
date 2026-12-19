"""Blender session file state, saves, and reversible path rebasing."""

from collections.abc import Mapping
import os
from pathlib import Path
from typing import Self

import bpy
from expression import NOTHING, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import Outcome
from rasm.records.stores import folder_made

from ..commands.native import called, Operation, Setting
from ..data.ids.ids import Handle

# --- [MODELS] ---------------------------------------------------------------------------


class BlendFile(msgspec.Struct, frozen=True, kw_only=True):
    """Session file state safe across loads."""

    path: Option[Path]
    dirty: bool
    version: tuple[int, int, int]
    autopack: bool
    blocked: Option[str]

    @classmethod
    def read(cls) -> Self:
        """Returns current file state."""
        version = bpy.data.version
        return cls(
            path=option.of_optional(bpy.data.filepath or None).map(Path),
            dirty=bpy.data.is_dirty,
            version=(version[0], version[1], version[2]),
            autopack=bpy.data.use_autopack,
            blocked=option.of_optional(bpy.app.autoexec_fail_message or None),
        )


class Rebased(msgspec.Struct, frozen=True, kw_only=True):
    """Paths under source directory moved under another directory."""

    source: Path
    target: Path


def saved(path: Path, operator: Operation, /, **params: Setting) -> Outcome[Path]:
    """Saves the session through a save operator and its keywords, returning the file written."""
    return folder_made(path.parent).bind(lambda _: called(operator, {"filepath": str(path), **params})).map(lambda _: path if params.get("copy") is True else Path(bpy.data.filepath))


# --- [PATHS]


def relinked(relink: Rebased | Mapping[tuple[Handle[bpy.types.ID], str], str]) -> dict[tuple[Handle[bpy.types.ID], str], str]:
    """Rewrites local writable paths, returning a relink mapping that restores them."""
    changes: dict[tuple[Handle[bpy.types.ID], str], str] = {}

    def rewritten(owner: bpy.types.ID, path: str) -> Option[str]:
        match relink:
            case Rebased(source=source, target=target):
                return (
                    Some(Path(os.path.abspath(bpy.path.abspath(path))))
                    .filter(lambda held: held.is_relative_to(source))
                    .map(lambda held: target / held.relative_to(source))
                    .map(lambda moved: bpy.path.relpath(str(moved)) if path.startswith("//") and moved.anchor == Path(bpy.data.filepath).anchor else str(moved))
                )
            case Mapping() as held:
                return option.of_optional(held.get((Handle.of(owner), path)))

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> str | None:
        after = NOTHING if meta.is_readonly else rewritten(owner, path).filter(lambda text: text != path)
        seq.iter(lambda text: changes.update({(Handle.of(owner), text): path}))(after.to_list())
        return after.to_optional()

    bpy.data.file_path_foreach(visited, flags={"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "SKIP_LINKED"})
    return changes


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "Rebased", "relinked", "saved"]
