"""Extra-isolated blend dependency packing over `blender-asset-tracer` (`rasm-extension[pack]`)."""

from collections.abc import Callable
from contextlib import ExitStack
from dataclasses import dataclass, field
from pathlib import Path, PurePath
from typing import override

from blender_asset_tracer.blendfile.exceptions import BlendFileError
from blender_asset_tracer.file_usage import Options
from blender_asset_tracer.pack import BATPacker, BATPackReporter, FileTransferProtocol
from blender_asset_tracer.path_rewriting_process import BackgroundProcessNotRunningError
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.records.faults import Fault, Faults, Outcome, Reason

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
    missing: list[tuple[Path, Fault]] = field(default_factory=list)

    @override
    def on_error_on_error(self, message: str, exception: Exception) -> None:
        self.faults.extend(Fault.of(Reason.FAILED, message, exception))

    @override
    def on_copy_start(self, src: Path, dest: PurePath) -> None:
        """Awaits the terminal copy event after any retries."""

    @override
    def on_copy_done(self, src: Path, dest: PurePath) -> None:
        self.copied.add(Path(dest))

    @override
    def on_copy_error(self, src: Path, dest: PurePath, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, dest, errormsg))

    @override
    def on_rewrite_start(self, blendfile: Path, save_to: Path) -> None:
        """Awaits the rewrite outcome."""

    @override
    def on_rewrite_done(self, blendfile: Path, save_to: Path) -> None:
        """Leaves the rewritten file with BAT for transfer."""

    @override
    def on_rewrite_error(self, blendfile: Path, save_to: Path, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, save_to, errormsg))

    @override
    def on_missing_file(self, blendfile: Path, relpath_in_pack: PurePath) -> None:
        self.missing.append((blendfile, Fault(reason=Reason.ABSENT, subject=str(relpath_in_pack), member=str(blendfile))))


# --- [OPERATIONS] -----------------------------------------------------------------------


def packing(
    target: Path | FileTransferProtocol, project: Path, finished: Callable[[Outcome[Pack]], Outcome[object]], /, *, options: Options | None = None, optional: Callable[[Path], bool] = lambda _: False
) -> Outcome[Pending[Pack]]:
    """Starts packing a saved blend file into a directory or through a BAT backend."""

    def started(source: Path) -> Outcome[Pending[Pack]]:
        def created() -> Pending[Pack]:
            report = PackReport()
            packer = BATPacker(
                project.resolve(),
                Options() if options is None else options,
                report,
                pack_target_dir=target if isinstance(target, Path) else None,
                file_transfer=None if isinstance(target, Path) else target,
            )

            def failed(faults: Faults) -> Faults:
                packer.abort()
                return faults

            def poll() -> Outcome[Option[Pack]]:
                return bat_called(source, packer.step).map_error(failed).bind(lambda pending: Ok(NOTHING) if pending else receipt(packer, report, optional).map(Some))

            with ExitStack() as release:
                release.callback(packer.abort)
                packer.start()
                release.pop_all()
            return Pending(target=source, poll=poll, finished=finished, cancel=packer.abort)

        return bat_called(source, created)

    session = BlendFile.read()
    return session.path.filter(lambda _: not session.dirty).to_result_with(lambda: Fault.of(Reason.UNMET, "session", member="saved session file")).bind(started)


def receipt(packer: BATPacker, report: PackReport, optional: Callable[[Path], bool], /) -> Outcome[Pack]:
    source = packer.source_file_info()
    missing = tuple((path != source.path_to_pack and optional(path), fault) for path, fault in report.missing)
    match (*report.faults, *(fault for skipped, fault in missing if not skipped)):
        case (first, *rest):
            return Error((first, *rest))
        case () if packer.is_aborted:
            return Error(Fault.of(HostReason.CANCELLED, source.source_path))
        case _:
            return bat_called(
                source.source_path,
                lambda: Pack(
                    blend=packer.blendfile_location_abspath(),
                    files=tuple(sorted(report.copied)),
                    skipped=tuple(fault for skipped, fault in missing if skipped),
                    transferred=packer.num_files_to_transfer(),
                ),
                receipt=True,
            )


def bat_called[T](subject: Path, step: Callable[[], T], /, *, receipt: bool = False) -> Outcome[T]:
    try:
        return Ok(step())
    except (OSError, BlendFileError, BackgroundProcessNotRunningError, RuntimeError, ValueError) as error:
        return Error(Fault.of(Reason.UNWRITABLE if receipt else Reason.UNREADABLE, subject, error))
    except AssertionError as error:
        if receipt:
            return Error(Fault.of(Reason.UNWRITABLE, subject, error))
        raise


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pack", "packing"]
