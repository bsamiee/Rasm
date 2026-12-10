"""Live local queue ownership and commands."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from datetime import timedelta
from enum import auto, StrEnum
from pathlib import Path
import socket
import socketserver
from threading import Event, Lock, Thread
from typing import Annotated, Final, IO, override
from uuid import UUID, uuid4

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import portalocker

from rasm_records import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Request(StrEnum):
    """Control of one live supervisor attempt."""

    PROBE = auto()
    STOP = auto()
    CANCEL_SHUTDOWN = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

_ADDRESS: Final = socket.inet_ntoa(socket.INADDR_LOOPBACK.to_bytes(4))
_TIMEOUT: Final = 0.5

# --- [MODELS] ---------------------------------------------------------------------------


class ControlAddress(msgspec.Struct, frozen=True, kw_only=True):
    """Loopback endpoint and identity of one supervisor attempt."""

    port: Annotated[int, msgspec.Meta(ge=1, le=65535)]
    attempt: UUID

    def send(self, request: Request) -> Outcome[None]:
        """Sends a request to the owning attempt and reads its acceptance."""
        try:
            with socket.create_connection((_ADDRESS, self.port), timeout=_TIMEOUT) as client:
                client.sendall(msgspec.json.encode((self.attempt, request)) + b"\n")
                return Ok(None) if client.recv(1) == b"1" else Error(Fault.of(Reason.ABSENT, request, member="matching queue phase"))
        except OSError as error:
            return Error(Fault.of(Reason.ABSENT, request, error, member="live queue supervisor"))


# --- [CODECS] ---------------------------------------------------------------------------

_REQUEST_DECODER: Final = msgspec.json.Decoder(tuple[UUID, Request])

# --- [SERVICES] -------------------------------------------------------------------------


class QueueControl:
    """Coordinates render cancellation and delayed power in the supervisor."""

    def __init__(self) -> None:
        """Starts in the rendering phase without a worker."""
        self._lock = Lock()
        self._cancelled = Event()
        self._phase: Request | None = Request.STOP
        self._worker: IO[bytes] | None = None

    @property
    def stopped(self) -> bool:
        """Reports whether the request cancelling the current phase was accepted."""
        return self._cancelled.is_set()

    def request(self, request: Request) -> bool:
        """Applies a request if its phase is current."""
        with self._lock:
            match request:
                case Request.PROBE:
                    return self._phase is Request.STOP and not self.stopped
                case self._phase:
                    self._cancelled.set()
                    if self._worker is not None:
                        self._worker.close()
                    return True
                case _:
                    return False

    def worker(self, pipe: IO[bytes] | None) -> None:
        """Holds the pipe that a later stop request closes to notify the worker, `stopped` reporting an earlier one."""
        with self._lock:
            self._worker = pipe

    def finish(self, phase: Request | None) -> bool:
        """Closes the current phase, opens the next one unless stopped, and reports whether the closed phase completed."""
        with self._lock:
            self._phase = None if self.stopped else phase
            return not self.stopped

    def power(self, delay: timedelta) -> bool:
        """Claims the power action if cancellation loses to the deadline."""
        self._cancelled.wait(delay.total_seconds())
        return self.finish(None)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def listening(control: QueueControl) -> Generator[ControlAddress]:
    """Serves controls scoped to a freshly bound endpoint."""
    attempt = uuid4()

    class Handler(socketserver.StreamRequestHandler):
        timeout = _TIMEOUT

        @override
        def handle(self) -> None:
            try:
                matched, request = _REQUEST_DECODER.decode(self.rfile.readline(128))
                self.wfile.write(b"%d" % (matched == attempt and control.request(request)))
            except (OSError, msgspec.DecodeError):
                return

    with socketserver.TCPServer((_ADDRESS, 0), Handler) as server:
        Thread(target=server.serve_forever).start()
        try:
            yield ControlAddress(port=server.server_address[1], attempt=attempt)
        finally:
            server.shutdown()


@contextmanager
def locked(path: Path, *, wait: bool = False) -> Generator[bool]:
    """Grants exclusive ownership of a stable file while its descriptor stays open."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("ab") as handle:
        flags = portalocker.LockFlags.EXCLUSIVE if wait else portalocker.LockFlags.EXCLUSIVE | portalocker.LockFlags.NON_BLOCKING
        yield catch(portalocker.lock, exception=portalocker.AlreadyLocked)(handle, flags).is_ok()


def leased[T](path: Path, operation: Callable[[], Outcome[T]], *, wait: bool = False) -> Outcome[T]:
    """Runs an operation while holding its queue's lease."""
    with ExitStack() as scope:
        try:
            acquired = scope.enter_context(locked(path, wait=wait))
        except (OSError, portalocker.LockException) as error:
            return Error(Fault.of(Reason.FAILED, path, error))
        return operation() if acquired else Error(Fault.of(Reason.UNMET, path, member="exclusive queue ownership"))
