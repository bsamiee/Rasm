"""Local queue control and supervisor cancellation."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from datetime import timedelta
from enum import auto, StrEnum
import socket
import socketserver
from threading import Condition, Thread
from typing import Annotated, Final, override
from uuid import UUID, uuid4

from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome
from rasm.render_jobs.errors import JobReason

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
            .map_error(lambda error: Fault.of(JobReason.UNREACHABLE, request, error, member="live queue supervisor"))
            .filter_with(bool, lambda _: Fault.of(JobReason.UNREACHABLE, request, member="matching queue phase"))
            .map(lambda _: None)
        )


# --- [CODECS] ---------------------------------------------------------------------------

REQUEST_DECODER: Final = msgspec.json.Decoder(tuple[UUID, Request])

# --- [SERVICES] -------------------------------------------------------------------------


class QueueControl:
    """Coordinates render cancellation and delayed power in the supervisor."""

    def __init__(self) -> None:
        """Starts in the rendering phase without a worker."""
        self._changed = Condition()
        self._cancelled = False
        self._phase: Request | None = Request.STOP

    @property
    def stopped(self) -> bool:
        """Reports whether the request cancelling the current phase was accepted."""
        return self._cancelled

    def request(self, request: Request) -> bool:
        """Applies a request if its phase is current."""
        with self._changed:
            match request:
                case Request.PROBE:
                    return self._phase is Request.STOP and not self.stopped
                case self._phase if not self.stopped:
                    self._cancelled = True
                    self._changed.notify_all()
                    return True
                case _:
                    return False

    def wait(self, delay: timedelta, ready: Callable[[], bool] = lambda: False) -> bool:
        """Wakes on cancellation, a ready worker, or timeout."""
        with self._changed:
            return self._changed.wait_for(lambda: self.stopped or ready(), delay.total_seconds())

    def wake(self) -> None:
        """Notifies the supervisor when its worker exits."""
        with self._changed:
            self._changed.notify_all()

    def finish(self, phase: Request | None) -> bool:
        """Closes the current phase, opens the next one unless stopped, and reports whether the closed phase completed."""
        with self._changed:
            self._phase = None if self.stopped else phase
            return not self.stopped

    def power(self, delay: timedelta) -> bool:
        """Claims the power action if cancellation loses to the deadline."""
        self.wait(delay)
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


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["ControlAddress", "QueueControl", "Request", "listening"]
