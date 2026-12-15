"""Open session: file state, saves through the host operators, path rewrites, packs through blender-asset-tracer, and projects."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import starmap
import os
from pathlib import Path, PurePath
from types import MappingProxyType
from typing import Literal, override, Self

from blender_asset_tracer.blendfile.exceptions import BlendFileError
from blender_asset_tracer.file_usage import Options
from blender_asset_tracer.pack import BATPacker, BATPackReporter
from blender_asset_tracer.path_rewriting_process import BackgroundProcessNotRunningError
import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy

from rasm.records import accumulated, Fault, Faults, folder_made, Outcome, Reason

from ..commands.operators import called, Operation, Setting
from ..data._ids.ownership import retained, tracked
from ..data._ids.store import Handle
from ..data._lifecycle.reports import Refusal
from ..data._rna.descriptors import Value
from ..data._rna.paths import RnaPath
from ..data._rna.snapshots import assigned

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


class Pack(msgspec.Struct, frozen=True, kw_only=True):
    """Packed blend file, every file the pack copied, faults of files the pack skipped, and the total and copied counts of its transfer."""

    blend: Path
    files: tuple[Path, ...]
    skipped: tuple[Fault, ...]
    transferred: tuple[int, int]


class TemplateVariable(msgspec.Struct, frozen=True, kw_only=True):
    """Project variable, value type choosing variable type, an absent description leaving the host's in place."""

    value: Path | str | int | float
    description: str | None = None


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Desired project state."""

    name: str
    root: Path
    variables: Mapping[str, TemplateVariable] = MappingProxyType({})
    libraries: Mapping[str, str] = MappingProxyType({})


# --- [SERVICES] -------------------------------------------------------------------------


class _PackReport(BATPackReporter):
    """blender-asset-tracer pack reporter holding a fault per missing file, refused copy, and refused rewrite."""

    __slots__ = ("_copied", "_faults")

    def __init__(self) -> None:
        """Starts with no copies and no faults."""
        self._copied: list[Path] = []
        self._faults: list[Fault] = []

    @property
    def copied(self) -> tuple[Path, ...]:
        """Files copied into the pack so far, in path order."""
        return tuple(sorted(self._copied))

    @property
    def skipped(self) -> tuple[Fault, ...]:
        """Faults reported so far, in report order."""
        return tuple(self._faults)

    @override
    def on_error_on_error(self, message: str, exception: Exception) -> None:
        """Holds a failed copy or rewrite callback."""
        self._faults.extend(Fault.of(Reason.FAILED, message, exception))

    @override
    def on_copy_start(self, src: Path, dest: PurePath) -> None:
        """Ignores a copy start."""

    @override
    def on_copy_done(self, src: Path, dest: PurePath) -> None:
        """Holds a finished copy."""
        self._copied.append(Path(dest))

    @override
    def on_copy_error(self, src: Path, dest: PurePath, errormsg: str) -> None:
        """Holds a refused copy."""
        self._faults.extend(Fault.of(Reason.UNWRITABLE, dest, errormsg))

    @override
    def on_rewrite_start(self, blendfile: Path, save_to: Path) -> None:
        """Ignores a rewrite start."""

    @override
    def on_rewrite_done(self, blendfile: Path, save_to: Path) -> None:
        """Ignores a finished rewrite."""

    @override
    def on_rewrite_error(self, blendfile: Path, save_to: Path, errormsg: str) -> None:
        """Holds a refused path rewrite."""
        self._faults.extend(Fault.of(Reason.UNWRITABLE, save_to, errormsg))

    @override
    def on_missing_file(self, blendfile: Path, relpath_in_pack: PurePath) -> None:
        """Holds a dependency missing on disk."""
        self._faults.extend(Fault.of(Reason.ABSENT, blendfile.parent, member=blendfile.name))


class Packing(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Active pack with its reporter, abort scope, and finish step."""

    packer: BATPacker
    report: _PackReport
    release: ExitStack
    finished: Callable[[Outcome[Pack]], Outcome[object]]

    @classmethod
    def started(cls, target: Path, project: Path, finished: Callable[[Outcome[Pack]], Outcome[object]], /) -> Outcome[Self]:
        """Starts copying the saved session and its dependencies, holding abort until completion."""
        report = _PackReport()
        packer = BATPacker(project, Options(), report, pack_target_dir=target)
        release = ExitStack()
        release.callback(packer.abort)
        return (
            option
            .of_optional(bpy.data.filepath or None)
            .filter(lambda _: not bpy.data.is_dirty)
            .to_result_with(lambda: Fault.of(Refusal.REQUIRED, "saved session file"))
            .bind(lambda _: _bat_called(packer.start).map_error(partial(Fault.of, Reason.UNREADABLE, project)).or_else_with(partial(_released, release)))
            .map(lambda _: cls(packer=packer, report=report, release=release, finished=finished))
        )

    @property
    def pack(self) -> Pack:
        """Pack so far: blend file, copied files, skipped files as faults, and transfer counts."""
        return Pack(blend=self.packer.blendfile_location_abspath(), files=self.report.copied, skipped=self.report.skipped, transferred=self.packer.num_files_to_transfer())

    def advanced(self) -> Outcome[Option[Self]]:
        """Runs one pack step, keeping the pack queued while steps remain, else finishing with the pack, or aborting and finishing with the refusal."""
        stepped: Result[bool, Exception] = _bat_called(self.packer.step)
        match stepped.map_error(partial(Fault.of, Reason.UNREADABLE, self.packer.project_root)):
            case Ok(pending) if pending:
                return Ok(Some(self))
            case Ok():
                self.release.pop_all()
                return self.finished(Ok(self.pack)).map(lambda _: NOTHING)
            case Error(faults):
                self.release.close()
                return self.finished(Error(faults)).map(lambda _: NOTHING)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SAVES]


def saved(path: Path, operator: Operation, /, **params: Setting) -> Outcome[Path]:
    """Saves the session through a save operator and its keywords, returning the file written.

    Args:
        path: File to write.
        operator: `bpy.ops.wm.save_mainfile` or `bpy.ops.wm.save_as_mainfile`.
        **params: Operator keywords besides `filepath` (`copy`, `compress`, `relative_remap`, `incremental`).

    Returns:
        Path of the written file, the session's new path unless saving a copy.
    """
    return folder_made(path.parent).bind(lambda _: called(operator, {"filepath": str(path), **params})).map(lambda _: path if params.get("copy") is True else Path(bpy.data.filepath))


# --- [PATHS]


def relinked(relink: Rebased | Mapping[tuple[Handle[bpy.types.ID], str], str]) -> dict[tuple[Handle[bpy.types.ID], str], str]:
    """Rewrites local writable paths, returning relink that restores them."""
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


# --- [PACKS]


def _released[T](release: ExitStack, faults: Faults) -> Outcome[T]:
    """Runs the held abort, keeping the refusal."""
    release.close()
    return Error(faults)


def _bat_called[T](step: Callable[[], T]) -> Result[T, OSError | BlendFileError | BackgroundProcessNotRunningError]:
    """Runs a packer operation, retaining file, blend format, and rewrite process failures."""
    result: Result[T, Exception] = catch(step, exception=Exception)()
    match result:
        case Ok(value):
            return Ok(value)
        case Error((OSError() | BlendFileError() | BackgroundProcessNotRunningError()) as error):
            return Error(error)
        case Error(error):
            raise error


# --- [PROJECTS]


def project_reconciled(project: Project) -> Outcome[None]:
    """Reconciles open project with desired state, removing items it created when any write refuses."""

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
                    .map_error(partial(Fault.of, Refusal.REFUSED, request))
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
                    .bind(lambda item: assigned(item, {**values, ("description",): variable.description}))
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

__all__ = ["BlendFile", "Pack", "Packing", "Project", "Rebased", "TemplateVariable", "project_reconciled", "relinked", "saved"]
