"""Startup module with a debugpy endpoint on SIGUSR2 or a BLENDER_DEBUGPY_PORT launch, and stack dumps on SIGUSR1 and fatal signals."""

import atexit
from contextlib import ExitStack
import faulthandler
import os
from pathlib import Path
import signal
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
    record.write_text(str(debugpy.listen(port)[1]), encoding="utf-8")


def _watch(record: Path, reader: int, /) -> None:
    """Opens the endpoint once a signal.SIGUSR2 dump arrives, as a main thread idle in Blender's event loop runs no Python signal handler."""
    match os.read(reader, 1):
        case b"":
            return
        case _:
            _listen(record, 0)


def _signals(services: ExitStack, stream: int, record: Path, port: int | None, /) -> None:
    faulthandler.register(signal.SIGUSR1, stream)
    services.callback(faulthandler.unregister, signal.SIGUSR1)
    match port:
        case None:
            reader, writer = os.pipe()
            services.callback(os.close, reader)
            services.callback(os.close, writer)
            os.set_blocking(writer, False)
            faulthandler.register(signal.SIGUSR2, writer, all_threads=False)
            services.callback(faulthandler.unregister, signal.SIGUSR2)
            threading.Thread(target=_watch, args=(record, reader), daemon=True).start()
        case _:
            previous = signal.signal(signal.SIGUSR2, signal.SIG_IGN)
            services.callback(signal.signal, signal.SIGUSR2, previous)


# --- [COMPOSITION] ----------------------------------------------------------------------


def register() -> None:
    """Enables the dumps and the signal.SIGUSR2 watch, then waits for a client at a BLENDER_DEBUGPY_PORT launch."""
    record = Path(tempfile.gettempdir(), "blender-debug", str(os.getpid()))
    record.parent.mkdir(parents=True, exist_ok=True)
    arming = record.with_suffix(".arming")
    stacks = record.with_suffix(".stacks")
    endpoint = record.with_suffix(".port")
    source = os.environ.pop("BLENDER_DEBUGPY_PORT", "")
    port = int(source) if source else None
    with ExitStack() as services:
        services.callback(endpoint.unlink, missing_ok=True)
        services.callback(stacks.unlink, missing_ok=True)
        services.callback(arming.unlink, missing_ok=True)
        stream = services.enter_context(arming.open("w", encoding="utf-8"))
        faulthandler.enable(stream)
        services.callback(faulthandler.disable)
        match sys.platform:
            case "win32":
                pass
            case _:
                _signals(services, stream.fileno(), endpoint, port)
        arming.replace(stacks)
        match port:
            case None:
                pass
            case _:
                _listen(endpoint, port)
                debugpy.wait_for_client()
        atexit.register(services.pop_all().close)
