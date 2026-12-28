"""Preparation requests and persisted queue submission outcomes."""

from collections.abc import Callable
from itertools import chain, starmap
from pathlib import Path
from shutil import rmtree
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import remove_file
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.supervision import LocalMachine, Run
from rasm.render_jobs.workers.targets import Target

# --- [TYPES] ----------------------------------------------------------------------------


class Refused(msgspec.Struct, frozen=True, kw_only=True):
    """Fault messages `prepare` stopped on."""

    messages: tuple[str, ...]

    @classmethod
    def preparation(cls, code: int | None, /) -> Self:
        """Describes a preparation process that ended without a receipt."""
        message = "Preparation stopped" if code is None else Fault.of(Reason.FAILED, RunCommand.PREPARE, code, member="process exited before recording a result")[0].message
        return cls(messages=(message,))


REFUSED_DECODER: Final = msgspec.json.Decoder(Refused)


class PrepareArguments(msgspec.Struct, frozen=True, kw_only=True):
    """Plan key and target `prepare` command reads."""

    plan: str
    target: Target
    source: str | None = None
    output_directory: str | None = None

    @property
    def capture(self) -> Option[Path]:
        """Location of the captured file beside the authored blend."""
        return option.of_optional(self.source).map(lambda source: Path(source).absolute().with_name(f".{self.plan}") / Path(source).name)

    def staging(self, source: Path, /) -> Path:
        """Job snapshots staged at the same depth as their published locations."""
        return source.absolute().parent / "snapshots" / f".{self.plan}"

    def released(self) -> Outcome[None]:
        """Removes the captured blend and its temporary directory."""

        def discard(operation: Callable[[Path], None], path: Path) -> Outcome[None]:
            match catch(operation, exception=OSError)(path):
                case Ok() | Error(error=FileNotFoundError()):
                    return Ok(None)
                case Error(error):
                    return Error(Fault.of(Reason.UNWRITABLE, path, error))

        files = self.capture.to_list()
        directories = (*((Path.rmdir, file.parent) for file in files), *((rmtree, self.staging(Path(source))) for source in option.of_optional(self.source).to_list()))
        return accumulated(chain(map(remove_file, files), starmap(discard, directories))).map(lambda _: None)


class Sent(msgspec.Struct, frozen=True, kw_only=True):
    """Sent queue with target and issued paths."""

    queue: RenderQueue
    target: Target
    issued: tuple[str, ...]

    def local(self, host: HostCommands) -> Option[Run]:
        """Local supervisor arguments derived from the sent queue."""
        match self.target:
            case LocalMachine() as target:
                return Some(Run(queue=str(host.files.inventory(self.queue.stem).path), target=target))
            case _:
                return NOTHING


SENT_DECODER: Final = msgspec.json.Decoder(Sent)

# --- [OPERATIONS] -----------------------------------------------------------------------


def no_trailing(command: str, trailing: tuple[str, ...]) -> Outcome[None]:
    """Refuses trailing arguments a command takes none of."""
    return Error(Fault.of(Reason.OUTSIDE, command, trailing, member="no trailing arguments")) if trailing else Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PrepareArguments", "Refused", "Sent"]
