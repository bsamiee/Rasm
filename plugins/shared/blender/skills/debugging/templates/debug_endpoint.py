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


def listen(record: Path, port: int, /) -> None:
    """Opens the endpoint with no bytecode written into Blender's bundle, and records its port."""
    sys.dont_write_bytecode = True
    debugpy.configure(subProcess=False, pythonEnv=os.environ | {"PYTHONDONTWRITEBYTECODE": "1"})
    record.with_suffix(".port").write_text(str(debugpy.listen(port)[1]))


def watch(record: Path, reader: int, /) -> None:
    """Opens the endpoint once a signal.SIGUSR2 dump arrives, as a main thread idle in Blender's event loop runs no Python signal handler."""
    match os.read(reader, 1):
        case b"":
            return
        case _:
            listen(record, 0)


# --- [COMPOSITION] ----------------------------------------------------------------------


def register() -> None:
    """Enables the dumps and the signal.SIGUSR2 watch, then waits for a client at a BLENDER_DEBUGPY_PORT launch."""
    record = Path(tempfile.gettempdir(), "blender-debug", str(os.getpid()))
    record.parent.mkdir(parents=True, exist_ok=True)
    arming = record.with_suffix(".arming")
    stacks = record.with_suffix(".stacks")
    port = os.environ.pop("BLENDER_DEBUGPY_PORT", "")
    with ExitStack() as services:
        services.callback(record.with_suffix(".port").unlink, missing_ok=True)
        services.callback(stacks.unlink, missing_ok=True)
        services.callback(arming.unlink, missing_ok=True)
        stream = services.enter_context(arming.open("w", encoding="utf-8"))
        faulthandler.enable(stream)
        services.callback(faulthandler.disable)
        match sys.platform, port:
            case "win32", _:
                pass
            case _, source:
                faulthandler.register(signal.SIGUSR1, stream)
                services.callback(faulthandler.unregister, signal.SIGUSR1)
                match source:
                    case "":
                        reader, writer = os.pipe()
                        services.callback(os.close, reader)
                        services.callback(os.close, writer)
                        os.set_blocking(writer, False)
                        faulthandler.register(signal.SIGUSR2, writer, all_threads=False)
                        services.callback(faulthandler.unregister, signal.SIGUSR2)
                        threading.Thread(target=watch, args=(record, reader), daemon=True).start()
                    case _:
                        signal.signal(signal.SIGUSR2, signal.SIG_IGN)
        arming.replace(stacks)
        atexit.register(services.pop_all().close)
    match port:
        case "":
            pass
        case value:
            listen(record, int(value))
            debugpy.wait_for_client()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register"]
