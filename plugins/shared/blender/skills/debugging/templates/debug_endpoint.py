"""Startup module with a debugpy endpoint on SIGUSR2 or a BLENDER_DEBUGPY_PORT launch, and stack dumps on SIGUSR1 and fatal signals."""

import atexit
from contextlib import ExitStack
import faulthandler
import os
from pathlib import Path
import signal
import socket
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).parents[1] / "modules"))

import debugpy

# --- [OPERATIONS] -----------------------------------------------------------------------


def _listen(record: Path, port: int, /) -> None:
    """Opens the endpoint with no bytecode written into Blender's bundle, and records its port."""
    sys.dont_write_bytecode = True
    debugpy.configure(subProcess=False, pythonEnv=os.environ | {"PYTHONDONTWRITEBYTECODE": "1"})
    _, listening_port = debugpy.listen(port)
    pending = record.with_suffix(".opening")
    try:
        pending.write_text(str(listening_port), encoding="utf-8")
        pending.replace(record)
    finally:
        pending.unlink(missing_ok=True)


def _watch(record: Path, reader: socket.socket, /) -> None:
    """Opens the endpoint once a signal.SIGUSR2 dump arrives, as a main thread idle in Blender's event loop runs no Python signal handler."""
    if reader.recv(1):
        _listen(record, 0)


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def register() -> None:
    """Enables the dumps and the signal.SIGUSR2 watch, then waits for a client at a BLENDER_DEBUGPY_PORT launch."""
    record = Path(tempfile.gettempdir(), "blender-debug", str(os.getpid()))
    record.parent.mkdir(parents=True, exist_ok=True)
    arming = record.with_suffix(".arming")
    stacks = record.with_suffix(".stacks")
    endpoint = record.with_suffix(".port")
    port = int(source) if (source := os.environ.pop("BLENDER_DEBUGPY_PORT", "")) else None
    with ExitStack() as services:
        services.callback(endpoint.unlink, missing_ok=True)
        services.callback(arming.unlink, missing_ok=True)
        stream = services.enter_context(arming.open("w", encoding="utf-8"))
        faulthandler.enable(stream)
        services.callback(faulthandler.disable)
        if sys.platform != "win32":
            faulthandler.register(signal.SIGUSR1, stream)
            services.callback(faulthandler.unregister, signal.SIGUSR1)
            previous = signal.signal(signal.SIGUSR2, signal.SIG_IGN)
            services.callback(signal.signal, signal.SIGUSR2, previous)
            if port is None:
                reader, writer = map(services.enter_context, socket.socketpair())
                writer.settimeout(0.0)
                watcher = threading.Thread(target=_watch, args=(endpoint, reader), daemon=True)
                watcher.start()
                services.callback(watcher.join)
                services.callback(writer.shutdown, socket.SHUT_WR)
                faulthandler.register(signal.SIGUSR2, writer.fileno())
                services.callback(faulthandler.unregister, signal.SIGUSR2)
        arming.replace(stacks)
        services.callback(stacks.unlink, missing_ok=True)
        if port is not None:
            _listen(endpoint, port)
            debugpy.wait_for_client()
        atexit.register(services.pop_all().close)
