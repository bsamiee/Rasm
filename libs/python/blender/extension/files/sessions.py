"""Blender session file state, saves, and reversible path rebasing."""

from collections import Counter
from collections.abc import Mapping
from functools import cache
import os
from pathlib import Path
from typing import Self

import bpy
from expression import Option, option
import msgspec

from rasm.records.faults import Outcome
from rasm.records.stores import folder_made

from ..commands.native import called, Operation, Setting
from ..data.ids.references import Handle

# --- [MODELS] ---------------------------------------------------------------------------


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


class Rebased(msgspec.Struct, frozen=True, kw_only=True):
    """Paths under source directory moved under another directory."""

    source: Path
    target: Path


def saved(path: Path, operator: Operation, /, **params: Setting) -> Outcome[Path]:
    """Saves the session through a save operator and its keywords, returning the file written."""
    return folder_made(path.parent).bind(lambda _: called(operator, {**params, "filepath": str(path)})).map(lambda _: path if params.get("copy") is True else Path(bpy.data.filepath))


# --- [PATHS]


def relinked(
    relink: Rebased | Mapping[tuple[Handle[bpy.types.ID], str, int], str] | Mapping[tuple[Handle[bpy.types.ID], str], str],
    /,
    *,
    subset: set[bpy.types.ID] | None = None,
    data: bpy.types.BlendData | None = None,
) -> dict[tuple[Handle[bpy.types.ID], str, int], str]:
    """Rewrites native path occurrences or restores an inverse in the same traversal scope."""
    originals: dict[tuple[Handle[bpy.types.ID], str, int], str] = {}
    slots: Counter[Handle[bpy.types.ID]] = Counter()
    database = bpy.data if data is None else data
    start = str(Path(database.filepath).parent) if database.filepath else None
    changes = {} if isinstance(relink, Rebased) else dict(relink.items())

    @cache
    def identified(owner: bpy.types.ID, /) -> Handle[bpy.types.ID]:
        return Handle.of(owner, data=database)

    def moved(path: str, rebase: Rebased) -> str | None:
        absolute = Path(os.path.abspath(bpy.path.abspath(path, start=start)))
        source = Path(os.path.abspath(rebase.source))
        match absolute.is_relative_to(source):
            case True:
                target = Path(os.path.abspath(rebase.target)) / absolute.relative_to(source)
                return os.fsdecode(bpy.path.relpath(str(target), start=start)) if path.startswith("//") and target.anchor == absolute.anchor else str(target)
            case False:
                return None

    def visited(owner: bpy.types.ID, path: str, meta: bpy.types.BlendDataPathMeta) -> str | None:
        handle = identified(owner)
        slot = slots[handle]
        slots[handle] += 1
        match meta.is_readonly, path:
            case False, source if source:
                target = moved(source, relink) if isinstance(relink, Rebased) else changes.get((handle, source, slot), changes.get((handle, source)))
                match target:
                    case str(new) if new != source:
                        originals[handle, new, slot] = source
                        return new
                    case _:
                        return None
            case _:
                return None

    database.file_path_foreach(visited, subset=subset, flags={"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "SKIP_LINKED"})
    return originals


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "Rebased", "relinked", "saved"]
