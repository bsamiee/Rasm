"""Extra-isolated blend dependency packing over `blender-asset-tracer` (`rasm-extension[pack]`)."""

from collections.abc import Callable
from contextlib import ExitStack
from dataclasses import dataclass
from functools import partial
from pathlib import Path, PurePath
from typing import override, Self

from blender_asset_tracer.blendfile.exceptions import BlendFileError
from blender_asset_tracer.file_usage import Options
from blender_asset_tracer.pack import BATPacker, BATPackReporter, FileTransferProtocol
from blender_asset_tracer.path_rewriting_process import BackgroundProcessNotRunningError
from expression import Error, NOTHING, Ok, Option, Result, Some
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ..errors import HostReason
from .sessions import BlendFile

# --- [MODELS] ---------------------------------------------------------------------------


class Pack(msgspec.Struct, frozen=True, kw_only=True):
    """Packed blend file, copied files, faults for skipped files, and total/copied transfer counts."""

    blend: Path
    files: tuple[Path, ...]
    skipped: tuple[Fault, ...]
    transferred: tuple[int, int]


# --- [SERVICES] -------------------------------------------------------------------------


class PackReport(BATPackReporter):
    """Reporter collecting copied paths and faults from a `BATPacker` transfer."""

    __slots__ = ("copied", "faults", "missing")

    def __init__(self) -> None:
        """Starts with empty copy and fault lists."""
        self.copied: list[Path] = []
        self.faults: list[Fault] = []
        self.missing: list[tuple[Path, Fault]] = []

    @override
    def on_error_on_error(self, message: str, exception: Exception) -> None:
        self.faults.extend(Fault.of(Reason.FAILED, message, exception))

    @override
    def on_copy_start(self, src: Path, dest: PurePath) -> None:
        """Wait for the copy result, since a backend can retry this operation."""

    @override
    def on_rewrite_start(self, blendfile: Path, save_to: Path) -> None:
        """Wait for the rewrite outcome before reporting a transfer."""

    @override
    def on_rewrite_done(self, blendfile: Path, save_to: Path) -> None:
        """BAT supplies the rewritten file to the transfer stage."""

    @override
    def on_copy_done(self, src: Path, dest: PurePath) -> None:
        self.copied.append(Path(dest))

    @override
    def on_copy_error(self, src: Path, dest: PurePath, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, dest, errormsg))

    @override
    def on_rewrite_error(self, blendfile: Path, save_to: Path, errormsg: str) -> None:
        self.faults.extend(Fault.of(Reason.UNWRITABLE, save_to, errormsg))

    @override
    def on_missing_file(self, blendfile: Path, relpath_in_pack: PurePath) -> None:
        self.missing.append((blendfile, Fault(reason=Reason.ABSENT, subject=str(relpath_in_pack), member=str(blendfile))))


@dataclass(slots=True, kw_only=True, eq=False)
class Packing:
    """Active `WorkStep` packing a saved `.blend` session and its linked dependencies into an isolated directory."""

    packer: BATPacker
    report: PackReport
    finished: Callable[[Outcome[Pack]], Outcome[object]]
    optional: Callable[[Path], bool]
    settled: bool = False

    @classmethod
    def started(
        cls,
        target: Path | FileTransferProtocol,
        project: Path,
        finished: Callable[[Outcome[Pack]], Outcome[object]],
        /,
        *,
        options: Options | None = None,
        optional: Callable[[Path], bool] = lambda _: False,
    ) -> Outcome[Self]:
        """Packs a clean saved session to a folder or a BAT transfer, holding abort until completion."""
        root = project.resolve()

        def started(source: Path) -> Outcome[Self]:
            report, settings = PackReport(), options if options is not None else Options()
            packer = BATPacker(root, settings, report, pack_target_dir=target) if isinstance(target, Path) else BATPacker(root, settings, report, file_transfer=target)
            with ExitStack() as release:
                release.callback(packer.abort)
                match bat_called(packer.start):
                    case Error(error):
                        return Error(Fault.of(Reason.UNREADABLE, source, error))
                    case Ok():
                        release.pop_all()
                        return Ok(cls(packer=packer, report=report, finished=finished, optional=optional))

        session = BlendFile.read()
        return session.path.filter(lambda _: not session.dirty).to_result_with(lambda: Fault.of(Reason.UNMET, "session", member="saved session file")).bind(started)

    def _receipt(self) -> Outcome[Pack]:
        packer = self.packer
        source = packer.source_file_info()
        missing = tuple((path != source.path_to_pack and self.optional(path), fault) for path, fault in self.report.missing)
        match (*self.report.faults, *(fault for optional, fault in missing if not optional)):
            case (first, *rest):
                return Error((first, *rest))
            case () if packer.is_aborted:
                return Error(Fault.of(HostReason.CANCELLED, source.source_path))
            case _:
                return bat_called(
                    lambda: Pack(
                        blend=packer.blendfile_location_abspath(),
                        files=tuple(sorted(set(self.report.copied))),
                        skipped=tuple(fault for optional, fault in missing if optional),
                        transferred=packer.num_files_to_transfer(),
                    ),
                    receipt=True,
                ).map_error(partial(Fault.of, Reason.UNWRITABLE, source.source_path))

    def close(self) -> None:
        """Aborts an incomplete transfer and shuts down the rewrite process."""
        match self.settled:
            case True:
                return
            case False:
                self.settled = True
                self.packer.abort()
                cancelled = Fault.of(HostReason.CANCELLED, self.packer.project_root)
                match self.finished(Error(cancelled)):
                    case Error(faults) if faults != cancelled:
                        raise RuntimeError("\n".join(fault.message for fault in faults))
                    case _:
                        pass

    def advanced(self) -> Outcome[Option[Self]]:
        """Advances one transfer step, finalizing with the pack on completion or aborting on failure."""
        if self.settled:
            return Ok(NOTHING)
        match bat_called(self.packer.step).map_error(partial(Fault.of, Reason.UNREADABLE, self.packer.project_root)):
            case Ok(True):
                return Ok(Some(self))
            case Ok():
                self.settled = True
                return self.finished(self._receipt()).map(lambda _: NOTHING)
            case Error() as error:
                self.settled = True
                self.packer.abort()
                return self.finished(error).map(lambda _: NOTHING)


# --- [OPERATIONS] -----------------------------------------------------------------------


def bat_called[T](step: Callable[[], T], *, receipt: bool = False) -> Result[T, OSError | BlendFileError | BackgroundProcessNotRunningError | RuntimeError | ValueError | AssertionError]:
    """Executes a `BATPacker` operation, capturing expected IO, blend-format, and rewrite-process failures."""
    try:
        return Ok(step())
    except (OSError, BlendFileError, BackgroundProcessNotRunningError, RuntimeError, ValueError) as error:
        return Error(error)
    except AssertionError as error:
        if receipt:
            return Error(error)
        raise


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pack", "Packing"]
