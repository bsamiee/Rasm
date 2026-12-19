"""Extra-isolated blend dependency packing over `blender-asset-tracer` (`rasm-extension[pack]`)."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from pathlib import Path, PurePath
from typing import override, Self

from blender_asset_tracer.blendfile.exceptions import BlendFileError
from blender_asset_tracer.file_usage import Options
from blender_asset_tracer.pack import BATPacker, BATPackReporter
from blender_asset_tracer.path_rewriting_process import BackgroundProcessNotRunningError
import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, Some
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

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

    __slots__ = ("_copied", "_faults")

    def __init__(self) -> None:
        """Starts with empty copy and fault lists."""
        self._copied: list[Path] = []
        self._faults: list[Fault] = []

    @property
    def copied(self) -> tuple[Path, ...]:
        """Files copied into the pack directory, sorted by path."""
        return tuple(sorted(self._copied))

    @property
    def skipped(self) -> tuple[Fault, ...]:
        """Faults reported during packing, in encounter order."""
        return tuple(self._faults)

    @override
    def on_error_on_error(self, message: str, exception: Exception) -> None:
        self._faults.extend(Fault.of(Reason.FAILED, message, exception))

    @override
    def on_copy_start(self, src: Path, dest: PurePath) -> None:
        pass

    @override
    def on_copy_done(self, src: Path, dest: PurePath) -> None:
        self._copied.append(Path(dest))

    @override
    def on_copy_error(self, src: Path, dest: PurePath, errormsg: str) -> None:
        self._faults.extend(Fault.of(Reason.UNWRITABLE, dest, errormsg))

    @override
    def on_rewrite_start(self, blendfile: Path, save_to: Path) -> None:
        pass

    @override
    def on_rewrite_done(self, blendfile: Path, save_to: Path) -> None:
        pass

    @override
    def on_rewrite_error(self, blendfile: Path, save_to: Path, errormsg: str) -> None:
        self._faults.extend(Fault.of(Reason.UNWRITABLE, save_to, errormsg))

    @override
    def on_missing_file(self, blendfile: Path, relpath_in_pack: PurePath) -> None:
        self._faults.extend(Fault.of(Reason.ABSENT, blendfile, member=relpath_in_pack))


class Packing(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Active `WorkStep` packing a saved `.blend` session and its linked dependencies into an isolated directory."""

    packer: BATPacker
    report: PackReport
    release: ExitStack
    finished: Callable[[Outcome[Pack]], Outcome[object]]

    @classmethod
    def started(cls, target: Path, project: Path, finished: Callable[[Outcome[Pack]], Outcome[object]], /) -> Outcome[Self]:
        """Starts copying a clean saved session into `target`, holding abort until completion."""

        def started(_: str) -> Outcome[Self]:
            report = PackReport()
            packer = BATPacker(project, Options(), report, pack_target_dir=target)
            with ExitStack() as release:
                release.callback(packer.abort)
                return bat_called(packer.start).map_error(partial(Fault.of, Reason.UNREADABLE, project)).map(lambda _: cls(packer=packer, report=report, release=release.pop_all(), finished=finished))

        return (
            option.of_optional(bpy.data.filepath or None).filter(lambda _: not bpy.data.is_dirty).to_result_with(lambda: Fault.of(Reason.UNMET, "session", member="saved session file")).bind(started)
        )

    @property
    def pack(self) -> Pack:
        """Current pack summary: blend path, copied files, skipped faults, and transfer counts."""
        return Pack(blend=self.packer.blendfile_location_abspath(), files=self.report.copied, skipped=self.report.skipped, transferred=self.packer.num_files_to_transfer())

    def advanced(self) -> Outcome[Option[Self]]:
        """Advances one transfer step, finalizing with the pack on completion or aborting on failure."""
        match bat_called(self.packer.step).map_error(partial(Fault.of, Reason.UNREADABLE, self.packer.project_root)):
            case Ok(True):
                return Ok(Some(self))
            case Ok():
                self.release.pop_all()
                return self.finished(Ok(self.pack)).map(lambda _: NOTHING)
            case Error(faults):
                self.release.close()
                return self.finished(Error(faults)).map(lambda _: NOTHING)


# --- [OPERATIONS] -----------------------------------------------------------------------


def bat_called[T](step: Callable[[], T]) -> Result[T, OSError | BlendFileError | BackgroundProcessNotRunningError]:
    """Executes a `BATPacker` operation, capturing expected IO, blend-format, and rewrite-process failures."""
    try:
        return Ok(step())
    except (OSError, BlendFileError, BackgroundProcessNotRunningError) as error:
        return Error(error)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pack", "Packing"]
