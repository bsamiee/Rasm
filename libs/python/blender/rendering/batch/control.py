"""Live local queue ownership, structured file leases, and loopback supervisor commands."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from datetime import timedelta
from enum import auto, StrEnum
from pathlib import Path
import socket
import socketserver
from threading import Event, Lock, Thread
from typing import Annotated, Final, override
from uuid import UUID, uuid4

from expression import Error
from expression.extra.result import catch
import msgspec
import portalocker
from portalocker.utils import LOCK_METHOD

from rasm.records.faults import Fault, Outcome, Reason

from ..errors import RenderReason

# --- [TYPES] ----------------------------------------------------------------------------


class Request(StrEnum):
    """Control of one live supervisor attempt."""

    PROBE = auto()
    STOP = auto()
    CANCEL_SHUTDOWN = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

ADDRESS: Final = socket.inet_ntoa(socket.INADDR_LOOPBACK.to_bytes(4))
TIMEOUT: Final = 0.5

# --- [MODELS] ---------------------------------------------------------------------------


class ControlAddress(msgspec.Struct, frozen=True, kw_only=True):
    """Loopback endpoint and identity of one supervisor attempt."""

    port: Annotated[int, msgspec.Meta(ge=1, le=65535)]
    attempt: UUID

    def send(self, request: Request) -> Outcome[None]:
        """Sends a request to the owning attempt and reads its acceptance."""

        def accepted() -> bool:
            with socket.create_connection((ADDRESS, self.port), timeout=TIMEOUT) as client:
                client.sendall(msgspec.json.encode((self.attempt, request)) + b"\n")
                return client.recv(1) == b"1"

        return (
            catch(accepted, exception=OSError)()
            .map_error(lambda error: Fault.of(RenderReason.UNREACHABLE, request, error, member="live queue supervisor"))
            .filter_with(bool, lambda _: Fault.of(RenderReason.UNREACHABLE, request, member="matching queue phase"))
            .map(lambda _: None)
        )


# --- [CODECS] ---------------------------------------------------------------------------

REQUEST_DECODER: Final = msgspec.json.Decoder(tuple[UUID, Request])

# --- [SERVICES] -------------------------------------------------------------------------


class QueueControl:
    """Coordinates render cancellation and delayed power in the supervisor."""

    def __init__(self) -> None:
        """Starts in the rendering phase without a worker."""
        self._lock = Lock()
        self._cancelled = Event()
        self._phase: Request | None = Request.STOP
        self._worker: Callable[[], object] | None = None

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
                case self._phase if not self.stopped:
                    self._cancelled.set()
                    cancel = self._worker
                case _:
                    return False
        match cancel:
            case None:
                pass
            case _:
                cancel()
        return True

    @contextmanager
    def worker(self, cancel: Callable[[], object]) -> Generator[None]:
        """Registers the worker's cancellation action for the duration of its wait."""
        with self._lock:
            self._worker = cancel
        try:
            yield
        finally:
            with self._lock:
                self._worker = None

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
        timeout = TIMEOUT

        @override
        def handle(self) -> None:
            try:
                matched, request = REQUEST_DECODER.decode(self.rfile.readline(128))
                self.wfile.write(b"%d" % (matched == attempt and control.request(request)))
            except (OSError, msgspec.DecodeError):
                return

    with socketserver.TCPServer((ADDRESS, 0), Handler) as server, ExitStack() as scope:
        Thread(target=server.serve_forever).start()
        scope.callback(server.shutdown)
        yield ControlAddress(port=server.server_address[1], attempt=attempt)


@contextmanager
def locked(path: Path, *, flags: portalocker.LockFlags = LOCK_METHOD) -> Generator[bool]:
    """Grants exclusive ownership of a stable file while its descriptor stays open."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with ExitStack() as scope:
        try:
            scope.enter_context(portalocker.Lock(path, mode="ab", flags=flags, fail_when_locked=True, raise_on_release_error=True))
        except portalocker.AlreadyLocked:
            yield False
        else:
            yield True


def leased[T](path: Path, operation: Callable[[], Outcome[T]], *, flags: portalocker.LockFlags = LOCK_METHOD) -> Outcome[T]:
    """Runs an operation while holding its queue's exclusive lease, returning `RenderReason.LOCKED` on contention without invoking `operation`."""
    with ExitStack() as scope:
        try:
            acquired = scope.enter_context(locked(path, flags=flags))
        except (OSError, portalocker.LockException) as error:
            return Error(Fault.of(Reason.FAILED, path, error))
        return operation() if acquired else Error(Fault.of(RenderReason.LOCKED, path, member="exclusive queue ownership"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ControlAddress", "QueueControl", "Request", "leased", "listening", "locked"]
