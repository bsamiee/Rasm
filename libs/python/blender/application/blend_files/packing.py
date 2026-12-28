"""Copying a blend file and every file it reads into one folder."""

from collections.abc import Callable
from contextlib import ExitStack
from dataclasses import dataclass, field
import os
from pathlib import Path, PurePath
from typing import override

from blender_asset_tracer.blendfile.exceptions import BlendFileError
from blender_asset_tracer.file_usage import Options
from blender_asset_tracer.pack import BATPacker, BATPackReporter, FileTransferProtocol
from blender_asset_tracer.path_rewriting_process import BackgroundProcessNotRunningError
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.blend_files.jobs import FileJob
from rasm.blend_files.session import BlendFile
from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Pack(msgspec.Struct, frozen=True, kw_only=True):
    """Packed blend file, the files copied beside it, a fault for each missing file let through, and the total and copied counts."""

    blend: Path
    files: tuple[Path, ...]
    skipped: tuple[Fault, ...]
    transferred: tuple[int, int]


@dataclass(slots=True)
class PackReport(BATPackReporter):
    copied: set[Path] = field(default_factory=set)
    faults: list[Fault] = field(default_factory=list)
    missing: dict[PurePath, Path] = field(default_factory=dict)

    @override
    def on_error_on_error(self, message: str, exception: Exception) -> None:
        self.faults.extend(Fault.of(Reason.FAILED, message, exception))

    @override
    def on_copy_start(self, src: Path, dest: PurePath) -> None:
        """Leaves a transfer unrecorded until its last attempt succeeds or fails."""

    @override
    def on_copy_done(self, src: Path, dest: PurePath) -> None:
        self.copied.add(Path(dest))

    @override
    def on_copy_error(self, src: Path, dest: PurePath, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, dest, errormsg, member=src))

    @override
    def on_rewrite_start(self, blendfile: Path, save_to: Path) -> None:
        """Leaves a rewrite unrecorded until it succeeds or fails."""

    @override
    def on_rewrite_done(self, blendfile: Path, save_to: Path) -> None:
        """Leaves the rewritten file to its own transfer."""

    @override
    def on_rewrite_error(self, blendfile: Path, save_to: Path, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, save_to, errormsg, member=blendfile))

    @override
    def on_missing_file(self, blendfile: Path, relpath_in_pack: PurePath) -> None:
        self.missing[relpath_in_pack] = blendfile

    def receipt(self, packer: BATPacker, optional: Callable[[Path], bool], /) -> Outcome[Pack]:
        source = packer.source_file_info().source_path
        origins = {info.relpath_in_pack: info.source_path for info in packer.all_files_to_copy().values()}
        missing = tuple(
            (origin != source and optional(origin), Fault(reason=Reason.ABSENT, subject=str(relative), member=str(origin)))
            for relative, emitted in self.missing.items()
            for origin in (origins.get(relative, emitted),)
        )
        match (*self.faults, *(fault for skipped, fault in missing if not skipped)):
            case (first, *rest):
                return Error((first, *rest))
            case () if packer.is_aborted:
                return Error(Fault.of(BlenderReason.CANCELLED, source))
            case _:
                return Ok(
                    Pack(
                        blend=packer.blendfile_location_abspath(),
                        files=tuple(sorted(self.copied)),
                        skipped=tuple(fault for skipped, fault in missing if skipped),
                        transferred=packer.num_files_to_transfer(),
                    )
                )


# --- [OPERATIONS] -----------------------------------------------------------------------


def pack(target: Path | FileTransferProtocol, /, *, project: Path | None = None, options: Options | None = None, optional: Callable[[Path], bool] = lambda _: False) -> Outcome[FileJob[Pack]]:
    """Copies the saved session and every file it reads below a folder, rewriting each path to its copy.

    Args:
        target: Folder to pack into, or a transfer that sends the files elsewhere.
        project: Folder whose layout the pack keeps, the active project's or else the one holding the blend.
        options: Dependency search of Blender Asset Tracer.
        optional: Whether a missing file may stay missing. Any other fails the pack.

    Returns:
        The job copying the files, or an `UNMET` fault for a session with unsaved changes or no file.
    """
    session = BlendFile.current()

    def started(source: Path) -> Outcome[FileJob[Pack]]:
        failures = (AssertionError, OSError, BlendFileError, BackgroundProcessNotRunningError, RuntimeError, ValueError)
        destination, transfer = (target.absolute(), None) if isinstance(target, Path) else (None, target)
        report = PackReport()
        try:
            packer = BATPacker(
                Path(os.path.abspath(project or session.project or source.parent)), Options() if options is None else options, report, pack_target_dir=destination, file_transfer=transfer
            )
            with ExitStack() as release:
                release.callback(packer.abort)
                packer.start()
                release.pop_all()
        except failures as error:
            return Error(Fault.of(Reason.UNREADABLE, source, error))

        def poll() -> Outcome[Option[Pack]]:
            try:
                return Ok(NOTHING) if packer.step() else report.receipt(packer, optional).map(Some)
            except failures as error:
                packer.abort()
                return Error(Fault.of(Reason.UNWRITABLE, source, error))

        return Ok(FileJob(target=source, poll=poll, cancel=packer.abort))

    saved = option.of_optional(session.path).filter(lambda _: not session.is_dirty)
    return saved.to_result_with(lambda: Fault.of(Reason.UNMET, "session", member="saved session file")).bind(started)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pack", "pack"]
