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

_ADDRESS: Final = "127.0.0.1"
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
                if client.recv(1) == b"1":
                    return Ok(None)
        except OSError as error:
            return Error(Fault.of(Reason.ABSENT, request, error, member="live queue supervisor"))
        return Error(Fault.of(Reason.ABSENT, request, member="matching queue phase"))


# --- [CODECS] ---------------------------------------------------------------------------

_REQUEST_DECODER: Final = msgspec.json.Decoder(tuple[UUID, Request])

# --- [SERVICES] -------------------------------------------------------------------------


class QueueControl:
    """Coordinates render cancellation and delayed power in the supervisor."""

    def __init__(self) -> None:
        """Starts in the rendering phase without a worker."""
        self._lock = Lock()
        self._stop = Event()
        self._cancel_power = Event()
        self._phase: Request | None = Request.STOP
        self._worker: IO[bytes] | None = None

    @property
    def stopped(self) -> bool:
        """Reports whether a stop request was accepted."""
        return self._stop.is_set()

    def request(self, request: Request) -> bool:
        """Applies a request if its phase is current."""
        with self._lock:
            match request:
                case Request.PROBE:
                    return self._phase is Request.STOP and not self.stopped
                case Request.STOP if self._phase is Request.STOP:
                    self._stop.set()
                    if self._worker is not None:
                        self._worker.close()
                    return True
                case Request.CANCEL_SHUTDOWN if self._phase is Request.CANCEL_SHUTDOWN:
                    self._cancel_power.set()
                    return True
                case _:
                    return False

    @contextmanager
    def worker(self, pipe: IO[bytes] | None) -> Generator[None]:
        """Holds the pipe that a stop request closes to notify the worker."""
        with self._lock:
            self._worker = pipe
            if self.stopped and pipe is not None:
                pipe.close()
        try:
            yield
        finally:
            with self._lock:
                self._worker = None

    def finish(self, *, power_pending: bool) -> bool:
        """Closes rendering controls and opens any pending power control."""
        with self._lock:
            completed = not self.stopped
            self._phase = Request.CANCEL_SHUTDOWN if completed and power_pending else None
            return completed

    def power(self, delay: timedelta) -> bool:
        """Claims the power action if cancellation loses to the deadline."""
        self._cancel_power.wait(delay.total_seconds())
        with self._lock:
            self._phase = None
            return not self._cancel_power.is_set()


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
                self.wfile.write(b"1" if matched == attempt and control.request(request) else b"0")
            except (OSError, msgspec.DecodeError):
                return

    with socketserver.TCPServer((_ADDRESS, 0), Handler) as server:
        serving = Thread(target=server.serve_forever)
        serving.start()
        try:
            yield ControlAddress(port=server.server_address[1], attempt=attempt)
        finally:
            server.shutdown()
            serving.join()


@contextmanager
def locked(path: Path, *, wait: bool = False) -> Generator[bool]:
    """Grants exclusive ownership of a stable file while its descriptor stays open."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("ab") as handle:
        flags = portalocker.LockFlags.EXCLUSIVE if wait else portalocker.LockFlags.EXCLUSIVE | portalocker.LockFlags.NON_BLOCKING
        try:
            portalocker.lock(handle, flags)
        except portalocker.AlreadyLocked:
            yield False
        else:
            yield True


def leased[T](path: Path, operation: Callable[[], Outcome[T]], *, wait: bool = False) -> Outcome[T]:
    """Runs an operation while holding its queue's lease."""
    with ExitStack() as scope:
        try:
            acquired = scope.enter_context(locked(path, wait=wait))
        except (OSError, portalocker.LockException) as error:
            return Error(Fault.of(Reason.FAILED, path, error))
        return operation() if acquired else Error(Fault.of(Reason.UNMET, path, member="exclusive queue ownership"))
