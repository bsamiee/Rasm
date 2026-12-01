"""Startup module that opens a debugpy endpoint on SIGUSR2 or at a BLENDER_DEBUGPY_PORT launch, and dumps every thread's stack on SIGUSR1 and fatal signals."""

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

FOLDER = Path(tempfile.gettempdir()) / "blender-debug"
PORT = FOLDER / f"{os.getpid()}.port"
STACKS = FOLDER / f"{os.getpid()}.stacks"

# --- [OPERATIONS] -----------------------------------------------------------------------


def listen(port: int, /) -> None:
    """Opens the endpoint, its adapter writing no bytecode into Blender's bundle, and records the port."""
    sys.dont_write_bytecode = True
    debugpy.configure(subProcess=False, pythonEnv=os.environ | {"PYTHONDONTWRITEBYTECODE": "1"})
    PORT.write_text(str(debugpy.listen(("127.0.0.1", port))[1]))


def watch(reader: int, /) -> None:
    """Opens the endpoint once a SIGUSR2 dump wakes the thread, as a main thread idle in Blender's event loop runs no Python signal handler."""
    if os.read(reader, 1):
        listen(0)


def release() -> None:
    """Removes the port and dump files of a process that exits normally."""
    for path in (PORT, STACKS):
        path.unlink(missing_ok=True)


# --- [COMPOSITION] ----------------------------------------------------------------------


def register() -> None:
    """Arms the dumps and the SIGUSR2 watch, then holds startup for a client when the port variable is set."""
    FOLDER.mkdir(parents=True, exist_ok=True)
    stacks = STACKS.open("w")
    faulthandler.enable(file=stacks, all_threads=True)
    faulthandler.register(signal.SIGUSR1, file=stacks, all_threads=True, chain=False)
    reader, writer = os.pipe()
    os.set_blocking(writer, False)
    faulthandler.register(signal.SIGUSR2, file=writer, all_threads=False, chain=False)
    threading.Thread(target=watch, args=(reader,), name="debug-endpoint", daemon=True).start()
    atexit.register(release)
    if port := os.environ.pop("BLENDER_DEBUGPY_PORT", None):
        listen(int(port))
        debugpy.wait_for_client()
