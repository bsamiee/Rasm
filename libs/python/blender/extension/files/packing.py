"""Extra-isolated blend dependency packing over `blender-asset-tracer` (`rasm-extension[pack]`)."""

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
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ..errors import HostReason
from .sessions import BlendFile, Pending

# --- [MODELS] ---------------------------------------------------------------------------


class Pack(msgspec.Struct, frozen=True, kw_only=True):
    """Packed blend file, copied files, faults for skipped files, and total/copied transfer counts."""

    blend: Path
    files: tuple[Path, ...]
    skipped: tuple[Fault, ...]
    transferred: tuple[int, int]


# --- [SERVICES] -------------------------------------------------------------------------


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
        """Leaves retried copies to BAT until their terminal result."""

    @override
    def on_copy_done(self, src: Path, dest: PurePath) -> None:
        self.copied.add(Path(dest))

    @override
    def on_copy_error(self, src: Path, dest: PurePath, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, dest, errormsg))

    @override
    def on_rewrite_start(self, blendfile: Path, save_to: Path) -> None:
        """Awaits the rewrite result."""

    @override
    def on_rewrite_done(self, blendfile: Path, save_to: Path) -> None:
        """Leaves the rewritten file with BAT for transfer."""

    @override
    def on_rewrite_error(self, blendfile: Path, save_to: Path, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, save_to, errormsg))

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
                return Error(Fault.of(HostReason.CANCELLED, source))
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


def packing(
    target: Path | FileTransferProtocol,
    finished: Callable[[Outcome[Pack]], Outcome[object] | None],
    /,
    *,
    project: Path | None = None,
    options: Options | None = None,
    optional: Callable[[Path], bool] = lambda _: False,
) -> Outcome[Pending[Pack]]:
    """Transfers a saved blend and its dependencies, preserving paths under its Blender project."""
    session = BlendFile.read()

    def started(source: Path) -> Outcome[Pending[Pack]]:
        report = PackReport()
        try:
            packer = BATPacker(
                Path(os.path.abspath(project or session.project or source.parent)),
                Options() if options is None else options,
                report,
                pack_target_dir=target.absolute() if isinstance(target, Path) else None,
                file_transfer=None if isinstance(target, Path) else target,
            )
            with ExitStack() as release:
                release.callback(packer.abort)
                packer.start()
                release.pop_all()
        except (AssertionError, OSError, BlendFileError, BackgroundProcessNotRunningError, RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNREADABLE, source, error))

        def poll() -> Outcome[Option[Pack]]:
            try:
                return Ok(NOTHING) if packer.step() else report.receipt(packer, optional).map(Some)
            except (AssertionError, OSError, BlendFileError, BackgroundProcessNotRunningError, RuntimeError, ValueError) as error:
                packer.abort()
                return Error(Fault.of(Reason.UNWRITABLE, source, error))

        return Ok(Pending(target=source, poll=poll, finished=finished, cancel=packer.abort))

    return session.path.filter(lambda _: not session.dirty).to_result_with(lambda: Fault.of(Reason.UNMET, "session", member="saved session file")).bind(started)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pack", "packing"]
