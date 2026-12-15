"""Startup module with a debugpy endpoint on SIGUSR2 or a BLENDER_DEBUGPY_PORT launch, and stack dumps on SIGUSR1 and fatal signals."""

import atexit
import faulthandler
import os
from pathlib import Path
import signal
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).parents[1] / "modules"))

import debugpy

# --- [CONSTANTS] ------------------------------------------------------------------------

RECORD = Path(tempfile.gettempdir(), "blender-debug", str(os.getpid()))

# --- [OPERATIONS] -----------------------------------------------------------------------


def listen(port: int, /) -> None:
    """Opens the endpoint with no bytecode written into Blender's bundle, and records its port."""
    sys.dont_write_bytecode = True
    debugpy.configure(subProcess=False, pythonEnv=os.environ | {"PYTHONDONTWRITEBYTECODE": "1"})
    RECORD.with_suffix(".port").write_text(str(debugpy.listen(port)[1]))


def watch(reader: int, /) -> None:
    """Opens the endpoint once a signal.SIGUSR2 dump arrives, as a main thread idle in Blender's event loop runs no Python signal handler."""
    match os.read(reader, 1):
        case b"":
            pass
        case _:
            listen(0)


def release() -> tuple[None, ...]:
    """Removes the files of a process that exits normally."""
    return tuple(map(Path.unlink, RECORD.parent.glob(f"{RECORD.name}.*")))


# --- [COMPOSITION] ----------------------------------------------------------------------


def register() -> None:
    """Enables the dumps and the signal.SIGUSR2 watch, then waits for a client at a BLENDER_DEBUGPY_PORT launch."""
    RECORD.parent.mkdir(parents=True, exist_ok=True)
    arming = RECORD.with_suffix(".arming")
    stacks = arming.open("w", encoding="utf-8")
    port = os.environ.pop("BLENDER_DEBUGPY_PORT", "")
    atexit.register(release)
    atexit.register(stacks.close)
    faulthandler.enable(stacks)
    atexit.register(faulthandler.disable)
    match signal:
        case _ if hasattr(signal, "SIGUSR1") and hasattr(signal, "SIGUSR2") and hasattr(faulthandler, "register") and hasattr(faulthandler, "unregister"):
            faulthandler.register(signal.SIGUSR1, stacks)
            atexit.register(faulthandler.unregister, signal.SIGUSR1)
            match port:
                case "":
                    reader, writer = os.pipe()
                    atexit.register(os.close, reader)
                    atexit.register(os.close, writer)
                    os.set_blocking(writer, False)
                    faulthandler.register(signal.SIGUSR2, writer, all_threads=False)
                    atexit.register(faulthandler.unregister, signal.SIGUSR2)
                    threading.Thread(target=watch, args=(reader,), daemon=True).start()
                case _:
                    signal.signal(signal.SIGUSR2, signal.SIG_IGN)
    arming.replace(RECORD.with_suffix(".stacks"))
    match port:
        case "":
            pass
        case value:
            listen(int(value))
            debugpy.wait_for_client()
