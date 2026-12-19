"""Session file inspection, saves, path rebasing, project reconciliation, and atomic filesystem primitives."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
import errno
from functools import partial
from itertools import starmap
import os
from pathlib import Path
import shutil
import sys
import tempfile
from types import MappingProxyType
from typing import Literal, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy

from rasm.records import accumulated, Fault, Outcome, Reason

from ..commands.operators import called, Operation, Setting
from ..data.ids.ids import Handle
from ..data.ids.ownership import retained, tracked
from ..data.rna.descriptors import Value
from ..data.rna.paths import RnaPath
from ..data.rna.snapshots import assigned
from ..errors import HostReason

if sys.platform == "darwin":
    import fcntl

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
        major, minor, patch = numpy.asarray(bpy.data.version).tolist()
        return cls(
            path=option.of_optional(bpy.data.filepath or None).map(Path),
            dirty=bpy.data.is_dirty,
            version=(major, minor, patch),
            autopack=bpy.data.use_autopack,
            blocked=option.of_optional(bpy.app.autoexec_fail_message or None),
        )


class Rebased(msgspec.Struct, frozen=True, kw_only=True):
    """Paths under source directory moved under another directory."""

    source: Path
    target: Path


class TemplateVariable(msgspec.Struct, frozen=True, kw_only=True):
    """Project variable, value type choosing variable type, an absent description leaving the host's in place."""

    value: Path | str | int | float
    description: str | None = None


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Desired Blender 5.4 project configuration."""

    name: str
    root: Path
    variables: Mapping[str, TemplateVariable] = MappingProxyType({})
    libraries: Mapping[str, str] = MappingProxyType({})


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FILESYSTEM]


def existing(path: Path) -> Path:
    """Returns deepest existing directory on an absolute path."""
    return next(filter(Path.is_dir, (path, *path.parents)))


def folder_made(path: Path, /) -> Outcome[Path]:
    """Ensures `path` and its parents exist, returning an `UNWRITABLE` fault on OS refusal."""
    return catch(Path.mkdir, exception=OSError)(path, parents=True, exist_ok=True).map(lambda _: path).map_error(partial(Fault.of, Reason.UNWRITABLE, path))


def flushed(*paths: Path) -> None:
    """Flushes files and POSIX directories durably, using `F_FULLFSYNC` on macOS."""
    posix = os.name == "posix"

    def synced(path: Path, /) -> None:
        with ExitStack() as held:
            descriptor = os.open(path, os.O_RDONLY if posix else os.O_RDWR)
            held.callback(os.close, descriptor)
            if sys.platform == "darwin":
                fcntl.fcntl(descriptor, fcntl.F_FULLFSYNC)
            else:
                os.fsync(descriptor)

    seq.iter(synced)(path for path in paths if path.is_file() or (posix and path.is_dir()))


def move_directory_no_clobber(source: Path, target: Path, /) -> None:
    """Moves a directory without clobbering an existing target, handling case-only renames and cross-device `EXDEV`."""
    if target.exists() or target.is_symlink():
        if target.exists() and source.samefile(target):
            source.replace(target)
            return
        raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), str(target))
    try:
        source.rename(target)
    except OSError as error:
        if error.errno != errno.EXDEV:
            raise
        with tempfile.TemporaryDirectory(dir=target.parent) as staging:
            staged = Path(staging) / target.name
            shutil.copytree(source, staged, symlinks=True)
            flushed(staged, *staged.rglob("*"))
            if target.exists() or target.is_symlink():
                raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), str(target)) from error
            staged.rename(target)
        shutil.rmtree(source)


def move_file_no_clobber(source: Path, target: Path, /) -> None:
    """Moves a file without overwriting `target`, supporting case-only renames and cross-device `EXDEV` staging."""
    try:
        target.hardlink_to(source)
    except FileExistsError:
        if source.samefile(target):
            source.replace(target)
            return
        raise
    except OSError as error:
        if error.errno != errno.EXDEV:
            raise
        with tempfile.TemporaryDirectory(dir=target.parent) as staging:
            staged = Path(staging) / target.name
            shutil.copy2(source, staged)
            flushed(staged)
            target.hardlink_to(staged)
            staged.unlink()
        source.unlink()
        return
    source.unlink()


def no_clobber_move(source: Path, target: Path, /) -> None:
    """Moves file or directory `source` onto free `target`, refusing overwrites and supporting cross-device `EXDEV`."""
    if source.is_dir() and not source.is_symlink():
        move_directory_no_clobber(source, target)
    else:
        move_file_no_clobber(source, target)
    flushed(*{source.parent, target.parent})


# --- [SAVES]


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
        after = NOTHING if meta.is_readonly else rewritten(owner, path)
        seq.iter(lambda text: changes.update({(Handle.of(owner), text): path}))(after.filter(lambda text: text != path).to_list())
        return after.to_optional()

    bpy.data.file_path_foreach(visited, flags={"SKIP_PACKED", "SKIP_WEAK_REFERENCES", "SKIP_LINKED"})
    return changes


# --- [PROJECTS]


def project_reconciled(project: Project) -> Outcome[None]:
    """Reconciles the active Blender 5.4 `bpy.data.project` with desired state, rolling back created entries on refusal."""

    def initialized() -> Outcome[bpy.types.BlenderProject]:
        return called(bpy.ops.project.new, {"name": project.name, "directory": str(project.root)}).bind(
            lambda _: option.of_optional(bpy.data.project).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.data", member="project"))
        )

    def reconciled(current: bpy.types.BlenderProject) -> Outcome[None]:
        variables, libraries = dict(current.variables.items()), tuple(current.asset_libraries.items())
        with ExitStack() as cleanup:

            def created[T](request: str, name: str, made: Callable[[], T | None], removed: Callable[[T], object]) -> Outcome[T]:
                return tracked(
                    cleanup,
                    removed,
                    catch(made, exception=RuntimeError)()
                    .map_error(partial(Fault.of, HostReason.REFUSED, request))
                    .bind(lambda item: option.of_optional(item).to_result_with(lambda: Fault.of(Reason.ABSENT, request, member=name))),
                )

            def placed(name: str, variable: TemplateVariable) -> Outcome[None]:
                kind: Literal["STRING", "INTEGER", "FLOAT"]
                values: Mapping[RnaPath, Value]
                match variable.value:
                    case Path() | str() as text:
                        kind = "STRING"
                        values = {("subtype",): "FILEPATH" if isinstance(text, Path) else "NONE", ("value",): str(text)}
                    case number:
                        kind = "INTEGER" if isinstance(number, int) else "FLOAT"
                        values = {("value",): number}

                def replaced() -> Outcome[bpy.types.ProjectVariable]:
                    seq.iter(current.variables.remove)(option.of_optional(variables.get(name)).to_list())
                    return created(repr(current.variables), name, lambda: current.variables.new(name, type=kind), current.variables.remove)

                return (
                    option
                    .of_optional(variables.get(name))
                    .filter(lambda item: item.type == kind)
                    .map(Ok)
                    .default_with(replaced)
                    .bind(lambda item: assigned(item, {**values, **({("description",): variable.description} if variable.description is not None else {})}))
                )

            def library(name: str, path: str) -> Outcome[None]:
                match tuple(item for held, item in libraries if held == name):
                    case ():
                        return created(repr(current.asset_libraries), name, lambda: current.asset_libraries.new(name=name, directory=path), current.asset_libraries.remove).map(lambda _: None)
                    case items:
                        return accumulated(assigned(item, {("path",): path}) for item in items).map(lambda _: None)

            def saved_project(_: object) -> Outcome[None]:
                return called(bpy.ops.project.config_save, {}).map(lambda _: None) if current.is_dirty else Ok(None)

            return retained(
                accumulated((assigned(current, {("name",): project.name}), *starmap(placed, project.variables.items()), *starmap(library, project.libraries.items()))).bind(saved_project), cleanup
            )

    match bpy.data.project:
        case bpy.types.BlenderProject(root_path=root) as current if Path(root) == project.root:
            return reconciled(current)
        case _:
            return initialized().bind(reconciled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "Project", "Rebased", "TemplateVariable", "existing", "folder_made", "no_clobber_move", "project_reconciled", "relinked", "saved"]
