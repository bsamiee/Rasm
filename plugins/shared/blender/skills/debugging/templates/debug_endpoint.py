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
    """Opens the endpoint once a SIGUSR2 dump arrives, as a main thread idle in Blender's event loop runs no Python signal handler."""
    if os.read(reader, 1):
        listen(0)


def release() -> None:
    """Removes the files of a process that exits normally."""
    for path in RECORD.parent.glob(f"{RECORD.name}.*"):
        path.unlink()


# --- [COMPOSITION] ----------------------------------------------------------------------


def register() -> None:
    """Enables the dumps and the SIGUSR2 watch, then waits for a client at a BLENDER_DEBUGPY_PORT launch."""
    RECORD.parent.mkdir(parents=True, exist_ok=True)
    arming = RECORD.with_suffix(".arming")
    stacks = arming.open("w")
    port = os.environ.pop("BLENDER_DEBUGPY_PORT", "")
    atexit.register(release)
    faulthandler.enable(stacks)
    if hasattr(faulthandler, "register") and hasattr(signal, "SIGUSR1") and hasattr(signal, "SIGUSR2"):
        faulthandler.register(signal.SIGUSR1, stacks)
        if port:
            signal.signal(signal.SIGUSR2, signal.SIG_IGN)
        else:
            reader, writer = os.pipe()
            os.set_blocking(writer, False)
            faulthandler.register(signal.SIGUSR2, writer, all_threads=False)
            threading.Thread(target=watch, args=(reader,), daemon=True).start()
    arming.replace(RECORD.with_suffix(".stacks"))
    if port:
        listen(int(port))
        debugpy.wait_for_client()
