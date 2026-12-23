"""Opens a debugpy listener in the process sys.remote_exec runs this script in, and answers its port to the loopback port derang awaits."""

from contextlib import suppress
import json
import shutil
import socket
import sys

# --- [OPERATIONS] -----------------------------------------------------------------------


def inject(*, site: str, host: str, answer: int, folder: str, children: bool) -> None:
    """Answers the listener's address, an existing adapter, or debugpy's refusal while Derang is waiting, touching the process only once Derang answers the connection."""
    shutil.rmtree(folder)
    with suppress(OSError), socket.create_connection((host, answer)) as answering:
        sys.path.insert(0, site)
        try:
            import debugpy

            match debugpy.get_debugger_endpoint():
                case None if debugpy.is_client_connected():
                    response = "listened"
                case None:
                    debugpy.configure(subProcess=children)
                    response = {"listening": debugpy.listen((host, 0))}
                case endpoint:
                    response = {"listening": endpoint}
        except (AttributeError, ImportError, OSError, RuntimeError) as error:
            response = {"refused": repr(error)}
        answering.sendall(json.dumps(response).encode())
